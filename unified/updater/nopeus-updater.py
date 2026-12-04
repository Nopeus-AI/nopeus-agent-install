#!/usr/bin/env python3
# Nopeus unified host updater
"""Narrow host updater for one unified Nopeus installation.

This service is the only host component with Docker access that the dashboard
can call. It exposes fixed status/check/update/rollback operations, never a
shell, Compose file, image, URL or filesystem path chosen by the caller. Every
request and result is appended to the installation audit log.
"""
from __future__ import annotations

import hmac
import ipaddress
import json
import os
import re
import signal
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import urllib.parse
from contextlib import suppress
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

SCHEMA_JOB = "nopeus.updater-job/v1"
JOB_RE = re.compile(r"^upd_[A-Za-z0-9_-]{8,80}$")
STEP_NAMES = ("backup", "pull", "dashboard", "agent", "health")
MAX_BODY = 8192
MAX_LOG = 100_000
UPDATE_TIMEOUT = 4 * 60 * 60


class ConfigError(RuntimeError):
    pass


class ApiError(RuntimeError):
    def __init__(self, status: int, message: str, extra: dict | None = None):
        super().__init__(message)
        self.status = status
        self.extra = extra or {}


class Config:
    def __init__(self) -> None:
        self.root = Path(os.environ.get("NOPEUS_INSTALL_ROOT", "/opt/nopeus")).resolve()
        self.token_file = Path(
            os.environ.get(
                "NOPEUS_UPDATER_TOKEN_FILE", str(self.root / "secrets" / "updater-token")
            )
        )
        self.bind_values = os.environ.get("NOPEUS_UPDATER_BIND", "127.0.0.1")
        self.port = int(os.environ.get("NOPEUS_UPDATER_PORT", "18775"))
        self.cli = Path(os.environ.get("NOPEUS_CLI", str(self.root / "nopeus"))).resolve()
        self.audit_log = Path(
            os.environ.get(
                "NOPEUS_UPDATER_AUDIT_LOG", str(self.root / "updater-audit.log")
            )
        ).resolve()
        self.jobs_dir = self.root / "updater" / "jobs"
        self.last_check_file = self.root / "updater" / "last-check.json"
        if self.audit_log.is_symlink():
            raise ConfigError("The updater audit log must not be a symlink")
        self.token = self._load_token()
        self.binds = self._validated_binds()
        self.audit_lock = threading.Lock()

    def _load_token(self) -> str:
        path = self.token_file
        if path.is_symlink() or not path.is_file():
            raise ConfigError(f"Updater token file is missing or not a regular file: {path}")
        stat = path.stat()
        if stat.st_mode & 0o077:
            raise ConfigError(f"Updater token file must not be readable by group/other: {path}")
        token = path.read_text(encoding="utf-8").strip()
        if len(token) < 32 or len(token) > 512 or any(ch.isspace() for ch in token):
            raise ConfigError("Updater token must be a single line of at least 32 characters")
        return token

    def _bridge_addresses(self) -> set[str]:
        allowed: set[str] = set()
        try:
            result = subprocess.run(
                ["ip", "-o", "addr", "show"],
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                timeout=10,
            )
        except (OSError, subprocess.TimeoutExpired):
            return allowed
        if result.returncode != 0:
            return allowed
        for line in result.stdout.splitlines():
            match = re.match(r"^\d+:\s+(\S+)\s+inet\s+([0-9.]+)/", line)
            if not match:
                continue
            interface, address = match.groups()
            if not (
                interface == "docker0"
                or interface == "docker_gwbridge"
                or re.fullmatch(r"br-[0-9a-f]{12}", interface)
            ):
                continue
            if Path(f"/sys/class/net/{interface}/bridge").is_dir():
                allowed.add(address)
        return allowed

    def _validated_binds(self) -> list[str]:
        requested = [
            item.strip()
            for item in self.bind_values.replace(";", ",").replace(" ", ",").split(",")
            if item.strip()
        ]
        if not requested:
            raise ConfigError("NOPEUS_UPDATER_BIND is empty")
        allowed_bridges = self._bridge_addresses()
        validated: list[str] = []
        for value in requested:
            try:
                address = ipaddress.ip_address(value)
            except ValueError as exc:
                raise ConfigError(f"Invalid updater bind address: {value}") from exc
            if address.is_loopback:
                validated.append(str(address))
                continue
            if str(address) in allowed_bridges:
                validated.append(str(address))
                continue
            raise ConfigError(
                f"Refusing to bind the updater to {value}: only loopback and local "
                "Docker bridge gateway addresses are allowed"
            )
        if self.port < 1 or self.port > 65535:
            raise ConfigError("NOPEUS_UPDATER_PORT must be between 1 and 65535")
        if self.root == Path("/") or not self.root.is_absolute():
            raise ConfigError("NOPEUS_INSTALL_ROOT must be a specific absolute directory")
        if self.root not in self.cli.parents:
            raise ConfigError("NOPEUS_CLI must be a regular file inside the install root")
        if not self.cli.is_file() or self.cli.is_symlink():
            raise ConfigError(f"Nopeus CLI is missing or not a regular file: {self.cli}")
        return validated

    @property
    def command(self) -> list[str]:
        if os.access(self.cli, os.X_OK):
            return [str(self.cli)]
        return [sys.executable, str(self.cli)]


def utcnow() -> str:
    import datetime as _dt

    return _dt.datetime.now(_dt.timezone.utc).replace(microsecond=0).isoformat().replace(
        "+00:00", "Z"
    )


def parse_json_document(raw: str) -> dict | None:
    """Parse a JSON object from pretty-printed or line-delimited command output."""
    text = (raw or "").strip()
    if not text:
        return None
    try:
        value = json.loads(text)
        if isinstance(value, dict):
            return value
    except ValueError:
        pass
    for line in reversed(text.splitlines()):
        try:
            value = json.loads(line)
        except ValueError:
            continue
        if isinstance(value, dict):
            return value
    return None


def atomic_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    descriptor, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        os.fchmod(descriptor, 0o600)
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(data, handle, indent=2, sort_keys=True)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
    except BaseException:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def read_json(path: Path) -> dict | None:
    try:
        if path.is_symlink() or not path.is_file():
            return None
        with path.open("r", encoding="utf-8") as handle:
            data = json.load(handle)
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


class Audit:
    def __init__(self, config: Config):
        self.config = config
        self.lock = threading.Lock()

    def write(self, entry: dict) -> None:
        payload = {"at": utcnow(), **entry}
        line = json.dumps(payload, sort_keys=True, separators=(",", ":")) + "\n"
        with self.lock:
            self.config.audit_log.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            descriptor = os.open(
                self.config.audit_log,
                os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW,
                0o600,
            )
            try:
                os.fchmod(descriptor, 0o600)
                os.write(descriptor, line.encode("utf-8"))
            finally:
                os.close(descriptor)


class Jobs:
    def __init__(self, config: Config, audit: Audit):
        self.config = config
        self.audit = audit
        self.lock = threading.RLock()
        self.jobs: dict[str, dict] = {}
        self.running_job: str | None = None
        self.config.jobs_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(self.config.jobs_dir, 0o700)
        self._load()

    def _path(self, job_id: str) -> Path:
        if not JOB_RE.fullmatch(job_id):
            raise ApiError(404, "Job not found")
        return self.config.jobs_dir / f"{job_id}.json"

    def _save(self, job: dict) -> None:
        atomic_json(self._path(job["id"]), job)

    def _load(self) -> None:
        changed = False
        for path in sorted(self.config.jobs_dir.glob("*.json")):
            if path.is_symlink():
                continue
            data = read_json(path)
            if not data or not JOB_RE.fullmatch(str(data.get("id", ""))):
                continue
            if data.get("state") in ("queued", "running"):
                data["state"] = "failed"
                data["finished_at"] = utcnow()
                data["error"] = "The updater restarted before this job finished."
                atomic_json(path, data)
                changed = True
            self.jobs[data["id"]] = data
        if changed:
            self.audit.write({"action": "jobs.recovered", "result": "failed"})

    def _new_job(self, from_release: str | None, to_release: str | None) -> dict:
        job_id = f"upd_{int(time.time())}_{os.urandom(6).hex()}"
        return {
            "schema": SCHEMA_JOB,
            "id": job_id,
            "state": "queued",
            "started_at": utcnow(),
            "finished_at": None,
            "from_release": from_release,
            "to_release": to_release,
            "steps": [
                {"name": name, "state": "pending", "detail": None}
                for name in STEP_NAMES
            ],
            "error": None,
            "rollback": None,
        }

    def _set_step(self, job: dict, name: str, state: str, detail: str | None) -> None:
        if name not in STEP_NAMES:
            return
        for item in job["steps"]:
            if item["name"] == name:
                item["state"] = state
                if detail:
                    item["detail"] = detail[:1000]
                return

    def _release_from_status(self) -> str | None:
        try:
            result = subprocess.run(
                self.config.command + ["status", "--json"],
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=60,
                env=self._environment(),
                cwd=str(self.config.root),
            )
            data = parse_json_document(result.stdout or "")
            return data.get("release") if isinstance(data, dict) else None
        except (OSError, ValueError, subprocess.TimeoutExpired):
            return None

    def _environment(self) -> dict:
        env = dict(os.environ)
        env["NOPEUS_INSTALL_ROOT"] = str(self.config.root)
        env["PYTHONUNBUFFERED"] = "1"
        return env

    def start_update(self) -> dict:
        with self.lock:
            if self.running_job is not None:
                raise ApiError(
                    409,
                    "An update or rollback is already running.",
                    {"job_id": self.running_job},
                )
            job = self._new_job(self._release_from_status(), None)
            self.jobs[job["id"]] = job
            self.running_job = job["id"]
            self._save(job)
        self.audit.write({"action": "update.start", "job_id": job["id"], "result": "accepted"})
        thread = threading.Thread(
            target=self._run_update, args=(job["id"],), name="nopeus-update", daemon=True
        )
        thread.start()
        return job

    def start_rollback(self, job_id: str) -> dict:
        with self.lock:
            job = self.get(job_id)
            if self.running_job is not None:
                raise ApiError(
                    409,
                    "An update or rollback is already running.",
                    {"job_id": self.running_job},
                )
            if job.get("state") != "failed":
                raise ApiError(409, "Only a failed job can be rolled back.")
            job["rollback"] = {
                "state": "running",
                "started_at": utcnow(),
                "database": "not rolled back; restore the matching backup",
            }
            self.running_job = job_id
            self._save(job)
        self.audit.write({"action": "rollback.start", "job_id": job_id, "result": "accepted"})
        thread = threading.Thread(
            target=self._run_rollback, args=(job_id,), name="nopeus-rollback", daemon=True
        )
        thread.start()
        return job

    def _finish_step_markers(self, job: dict) -> None:
        for item in job["steps"]:
            if item["state"] != "succeeded":
                item["state"] = "succeeded"
                if not item["detail"]:
                    item["detail"] = "completed"

    def _parse_marker(self, job: dict, line: str) -> None:
        if not line.startswith("NOPEUS_STEP "):
            return
        parts = line[len("NOPEUS_STEP ") :].split(" ", 2)
        if len(parts) < 2:
            return
        name, state = parts[0], parts[1]
        detail = parts[2] if len(parts) > 2 else None
        if state in ("running", "succeeded", "failed", "pending"):
            self._set_step(job, name, state, detail)

    def _run_update(self, job_id: str) -> None:
        job = self.get(job_id)
        job["state"] = "running"
        job["started_at"] = utcnow()
        self._save(job)
        stdout_path = self.config.root / "updater" / f".{job_id}.stdout"
        stderr_lines: list[str] = []
        return_code = 1
        process: subprocess.Popen | None = None
        try:
            with stdout_path.open("w", encoding="utf-8") as stdout:
                os.chmod(stdout_path, 0o600)
                process = subprocess.Popen(
                    self.config.command + ["update", "--yes", "--json"],
                    cwd=str(self.config.root),
                    env=self._environment(),
                    stdout=stdout,
                    stderr=subprocess.PIPE,
                    text=True,
                    bufsize=1,
                )
                assert process.stderr is not None

                def read_stderr() -> None:
                    assert process is not None and process.stderr is not None
                    for line in process.stderr:
                        if len("".join(stderr_lines)) < MAX_LOG:
                            stderr_lines.append(line)
                        with self.lock:
                            self._parse_marker(job, line.rstrip("\n"))
                            self._save(job)

                reader = threading.Thread(target=read_stderr, name="nopeus-update-log", daemon=True)
                reader.start()
                try:
                    return_code = process.wait(timeout=UPDATE_TIMEOUT)
                except subprocess.TimeoutExpired:
                    process.kill()
                    return_code = process.wait(timeout=30)
                    raise
                finally:
                    reader.join(timeout=10)
            raw = stdout_path.read_text(encoding="utf-8", errors="replace").strip()
            parsed: dict = parse_json_document(raw) or {}
            with self.lock:
                if return_code == 0 and parsed.get("ok", False):
                    job["state"] = "succeeded"
                    job["finished_at"] = utcnow()
                    job["to_release"] = parsed.get("release") or job.get("to_release")
                    self._finish_step_markers(job)
                    if not parsed.get("updated", True):
                        for item in job["steps"]:
                            item["state"] = "succeeded"
                            item["detail"] = item["detail"] or "already current"
                else:
                    job["state"] = "failed"
                    job["finished_at"] = utcnow()
                    job["error"] = (
                        str(parsed.get("error"))[:2000]
                        if parsed.get("error")
                        else ("".join(stderr_lines).strip()[-2000:] or f"update exited {return_code}")
                    )
                    for item in job["steps"]:
                        if item["state"] == "running":
                            item["state"] = "failed"
                self._save(job)
        except (OSError, subprocess.TimeoutExpired, ValueError) as exc:
            with self.lock:
                job["state"] = "failed"
                job["finished_at"] = utcnow()
                job["error"] = str(exc)[:2000]
                for item in job["steps"]:
                    if item["state"] == "running":
                        item["state"] = "failed"
                self._save(job)
        except BaseException as exc:  # defensive: never leave a job running
            with self.lock:
                job["state"] = "failed"
                job["finished_at"] = utcnow()
                job["error"] = f"{type(exc).__name__}: {exc}"[:2000]
                self._save(job)
        finally:
            try:
                stdout_path.unlink()
            except OSError:
                pass
            with self.lock:
                self.running_job = None
            self.audit.write(
                {
                    "action": "update.finish",
                    "job_id": job_id,
                    "result": job.get("state"),
                    "error": job.get("error"),
                }
            )

    def _run_rollback(self, job_id: str) -> None:
        job = self.get(job_id)
        stderr_text = ""
        try:
            result = subprocess.run(
                self.config.command + ["rollback", "--yes", "--json"],
                cwd=str(self.config.root),
                env=self._environment(),
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=UPDATE_TIMEOUT,
            )
            stderr_text = result.stderr or ""
            if result.returncode == 0:
                job["state"] = "rolled_back"
                job["finished_at"] = utcnow()
                job["rollback"] = {
                    **(job.get("rollback") or {}),
                    "state": "succeeded",
                    "finished_at": utcnow(),
                    "database": "not rolled back; restore the matching backup",
                }
                job["steps"].append(
                    {
                        "name": "rollback",
                        "state": "succeeded",
                        "detail": job.get("from_release"),
                    }
                )
            else:
                job["state"] = "failed"
                job["error"] = (stderr_text.strip() or "rollback failed")[-2000:]
                job["rollback"] = {
                    **(job.get("rollback") or {}),
                    "state": "failed",
                    "finished_at": utcnow(),
                    "database": "not rolled back; restore the matching backup",
                }
        except (OSError, subprocess.TimeoutExpired) as exc:
            job["state"] = "failed"
            job["error"] = str(exc)[:2000]
            job["rollback"] = {
                **(job.get("rollback") or {}),
                "state": "failed",
                "finished_at": utcnow(),
            }
        finally:
            with self.lock:
                self._save(job)
                self.running_job = None
            self.audit.write(
                {
                    "action": "rollback.finish",
                    "job_id": job_id,
                    "result": job.get("state"),
                }
            )

    def get(self, job_id: str) -> dict:
        if not JOB_RE.fullmatch(job_id):
            raise ApiError(404, "Job not found")
        with self.lock:
            data = read_json(self._path(job_id))
            if data:
                self.jobs[job_id] = data
                return json.loads(json.dumps(data))
            job = self.jobs.get(job_id)
            if job is None:
                raise ApiError(404, "Job not found")
            return json.loads(json.dumps(job))

    def status(self) -> dict:
        with self.lock:
            return {
                "running_job": self.running_job,
                "jobs": len(self.jobs),
            }


class Updater:
    def __init__(self, config: Config):
        self.config = config
        self.audit = Audit(config)
        self.jobs = Jobs(config, self.audit)

    def _run_cli(self, args: list[str], timeout: int) -> tuple[int, dict | None, str]:
        try:
            result = subprocess.run(
                self.config.command + args,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=timeout,
                cwd=str(self.config.root),
                env={**os.environ, "NOPEUS_INSTALL_ROOT": str(self.config.root)},
            )
        except subprocess.TimeoutExpired:
            return 124, None, "command timed out"
        except OSError as exc:
            return 125, None, str(exc)
        parsed = parse_json_document(result.stdout or "")
        return result.returncode, parsed, (result.stderr or "").strip()

    def status(self) -> dict:
        code, parsed, stderr = self._run_cli(["status", "--json"], 8)
        if parsed is not None:
            parsed.setdefault("ok", False)
            return parsed
        return {
            "ok": False,
            "node": socket.gethostname(),
            "release": None,
            "install_root": str(self.config.root),
            "images": {},
            "services": [],
            "last_backup": None,
            "last_check": None,
            "error": stderr or f"status exited {code}",
            "checked_at": utcnow(),
        }

    def check(self) -> dict:
        code, parsed, stderr = self._run_cli(["update", "--check", "--json"], 25)
        if parsed is None:
            raise ApiError(502, f"Update check failed: {stderr or f'exit {code}'}")
        if parsed.get("ok") is False or "compatible" not in parsed:
            raise ApiError(502, str(parsed.get("error") or "Update check failed."))
        atomic_json(self.config.last_check_file, parsed)
        if not parsed.get("compatible", False):
            raise ApiError(422, "The available release is not compatible.", parsed)
        return parsed

    def start_update(self, body: bytes) -> dict:
        if body:
            try:
                data = json.loads(body.decode("utf-8"))
            except (UnicodeDecodeError, ValueError) as exc:
                raise ApiError(400, "Request body must be a JSON object") from exc
            if not isinstance(data, dict) or set(data) - {"confirm"}:
                raise ApiError(400, 'The only allowed request field is {"confirm": true}')
            if "confirm" in data and data["confirm"] is not True:
                raise ApiError(400, 'confirm must be true when supplied')
        return self.jobs.start_update()

    def check_request(self, body: bytes) -> dict:
        if body:
            try:
                data = json.loads(body.decode("utf-8"))
            except (UnicodeDecodeError, ValueError) as exc:
                raise ApiError(400, "Request body must be a JSON object") from exc
            if data != {}:
                raise ApiError(400, "This endpoint accepts only an empty JSON object")
        return self.check()


class Handler(BaseHTTPRequestHandler):
    server_version = "NopeusUpdater/1"
    sys_version = ""
    protocol_version = "HTTP/1.1"

    @property
    def updater(self) -> Updater:
        return self.server.updater  # type: ignore[attr-defined]

    def log_message(self, fmt: str, *args) -> None:
        return

    def _authorized(self) -> bool:
        header = self.headers.get("Authorization", "")
        if not header.startswith("Bearer "):
            return False
        token = header[len("Bearer ") :].strip()
        return bool(token) and hmac.compare_digest(token, self.updater.config.token)

    def _send(self, status: int, payload: dict, headers: dict | None = None) -> None:
        body = json.dumps(payload, indent=2, sort_keys=True).encode("utf-8") + b"\n"
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Connection", "close")
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.close_connection = True
        with suppress(BrokenPipeError, ConnectionResetError):
            self.wfile.write(body)

    def _read_body(self) -> bytes:
        length_header = self.headers.get("Content-Length", "0")
        try:
            length = int(length_header)
        except ValueError as exc:
            raise ApiError(400, "Invalid Content-Length") from exc
        if length < 0 or length > MAX_BODY:
            raise ApiError(413, "Request body is too large")
        if length == 0:
            return b""
        if not (self.headers.get("Content-Type") or "").lower().startswith("application/json"):
            raise ApiError(415, "Content-Type must be application/json")
        body = self.rfile.read(length)
        if len(body) != length:
            raise ApiError(400, "Incomplete request body")
        return body

    def _handle(self, method: str) -> None:
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        status = 500
        job_id = None
        try:
            if not self._authorized():
                raise ApiError(401, "Unauthorized", {"configured": True})
            if parsed.query:
                raise ApiError(400, "Query parameters are not accepted")
            body = self._read_body() if method == "POST" else b""
            if method == "GET" and path == "/v1/status":
                status, payload = 200, self.updater.status()
            elif method == "POST" and path == "/v1/check":
                status, payload = 200, self.updater.check_request(body)
            elif method == "POST" and path == "/v1/update":
                job = self.updater.start_update(body)
                job_id = job["id"]
                status, payload = 202, {**job, "job_id": job["id"]}
            elif method == "GET" and path.startswith("/v1/jobs/"):
                parts = path.split("/")
                if len(parts) != 4:
                    raise ApiError(404, "Not found")
                job_id = parts[3]
                status, payload = 200, self.updater.jobs.get(job_id)
            elif method == "POST" and path.startswith("/v1/jobs/") and path.endswith("/rollback"):
                parts = path.split("/")
                if len(parts) != 5:
                    raise ApiError(404, "Not found")
                if body:
                    raise ApiError(400, "This endpoint does not accept a request body")
                job_id = parts[3]
                status, payload = 202, self.updater.jobs.start_rollback(job_id)
            else:
                raise ApiError(404, "Not found")
        except ApiError as exc:
            status = exc.status
            payload = {"ok": False, "error": str(exc), **exc.extra}
            if status == 401:
                payload["configured"] = True
        except Exception:
            status = 500
            payload = {"ok": False, "error": "Internal updater error"}
            self.updater.audit.write(
                {
                    "action": "error",
                    "method": method,
                    "path": path,
                    "job_id": job_id,
                    "error": traceback.format_exc(limit=4)[-2000:],
                }
            )
        self._send(status, payload, {"WWW-Authenticate": "Bearer"} if status == 401 else None)
        self.updater.audit.write(
            {
                "action": "request",
                "method": method,
                "path": path,
                "status": status,
                "job_id": job_id,
                "remote": self.client_address[0] if self.client_address else None,
            }
        )

    def do_GET(self) -> None:
        self._handle("GET")

    def do_POST(self) -> None:
        self._handle("POST")


class ThreadingServer(socketserver.ThreadingMixIn, HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def main() -> int:
    try:
        config = Config()
    except (ConfigError, ValueError) as exc:
        print(f"nopeus-updater: {exc}", file=sys.stderr)
        return 2
    updater = Updater(config)
    servers: list[ThreadingServer] = []
    try:
        for bound in config.binds:
            server = ThreadingServer((bound, config.port), Handler)
            server.updater = updater  # type: ignore[attr-defined]
            servers.append(server)
    except OSError as exc:
        for server in servers:
            server.server_close()
        print(f"nopeus-updater: could not bind: {exc}", file=sys.stderr)
        return 1
    stop = threading.Event()

    def request_stop(signum, frame) -> None:
        stop.set()

    signal.signal(signal.SIGTERM, request_stop)
    signal.signal(signal.SIGINT, request_stop)
    threads = []
    for server in servers:
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.25}, daemon=True)
        thread.start()
        threads.append(thread)
    updater.audit.write(
        {
            "action": "start",
            "result": "listening",
            "binds": config.binds,
            "port": config.port,
            "install_root": str(config.root),
        }
    )
    while not stop.wait(0.5):
        pass
    for server in servers:
        server.shutdown()
        server.server_close()
    for thread in threads:
        thread.join(timeout=5)
    updater.audit.write({"action": "stop", "result": "stopped"})
    return 0


if __name__ == "__main__":
    sys.exit(main())
