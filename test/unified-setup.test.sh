#!/usr/bin/env bash
# Guided setup must be terminal-only and must never rewrite state when it cannot prompt.
set -euo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cli="$repo/unified/nopeus"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

"$cli" --help >"$work/help"
grep -Fq 'setup' "$work/help"

if "$cli" --install-root "$work/root" setup </dev/null >"$work/no-tty.out" 2>&1; then
  echo 'setup without a terminal succeeded' >&2
  exit 1
fi
grep -Fq 'needs a terminal' "$work/no-tty.out"
[[ ! -e "$work/root/setup.json" ]] || { echo 'no-tty setup wrote state' >&2; exit 1; }

python3 - "$cli" <<'PY'
import importlib.machinery
import importlib.util
import sys

loader = importlib.machinery.SourceFileLoader("nopeus_cli", sys.argv[1])
spec = importlib.util.spec_from_loader(loader.name, loader)
cli = importlib.util.module_from_spec(spec)
loader.exec_module(cli)

assert cli.normalize_domain("https://Dash.Example.com/") == "dash.example.com"
assert cli.normalize_domain("dash.example.com.") == "dash.example.com"
for bad in ("", "https://bad domain", "https://dash.example.com/path", "http://"):
    try:
        cli.normalize_domain(bad)
    except cli.NopeusError:
        pass
    else:
        raise AssertionError(f"accepted invalid domain: {bad!r}")
state = cli.default_setup()
assert state["step"] == cli.SETUP_DOMAIN and state["completed"] is False

import json
import pathlib
import tempfile

root = pathlib.Path(tempfile.mkdtemp())
(root / "business").mkdir()
inst = {"business": {"compose": str(root / "business" / "compose.yaml")}}
cli.write_caddyfile(inst, "dash.example.com")
text = (root / "business" / "Caddyfile").read_text()
assert "reverse_proxy dashboard:8080" in text
assert text.startswith("# Nopeus managed TLS proxy")

# Coolify Traefik integration writes only managed files and keeps the
# dashboard on loopback while giving Traefik a shared-network alias.
business = root / "business"
business.mkdir(exist_ok=True)
dynamic = root / "dynamic"
dynamic.mkdir()
inst = {
    "business": {
        "compose": str(business / "compose.yaml"),
        "env": str(business / ".env"),
        "project": "nopeus-business",
    }
}
proxy = cli.configure_existing_proxy(
    root,
    inst,
    "dash.example.com",
    {
        "container": "coolify-proxy",
        "network": "coolify",
        "dynamic_dir": dynamic,
        "resolver": "letsencrypt",
    },
)
route_path = pathlib.Path(proxy["dynamic_config"])
route_text = route_path.read_text()
assert route_text.startswith("# Nopeus managed existing-proxy route")
route = json.loads(route_text.split("\n", 1)[1])
router = route["http"]["routers"][proxy["router"]]
assert router["rule"] == "Host(`dash.example.com`)"
assert router["tls"]["certResolver"] == "letsencrypt"
service = route["http"]["services"][proxy["service"]]
assert service["loadBalancer"]["servers"][0]["url"].endswith(":8080")
override = pathlib.Path(proxy["compose_override"]).read_text()
assert override.startswith("# Nopeus managed existing-proxy override")
assert "external: true" in override
assert 'name: "coolify"' in override
command = cli.compose_command(inst, "business", "up", "-d", "dashboard")
assert str(proxy["compose_override"]) in command
cli.remove_existing_proxy(root, inst)
assert not route_path.exists()
assert not pathlib.Path(proxy["compose_override"]).exists()
assert "proxy" not in inst

# Exercise the setup decision tree without Docker or a real DNS lookup.
def run_setup_case(
    *,
    resolved,
    port_busy,
    proxy,
    confirms,
    front_proxy=False,
):
    root = pathlib.Path(tempfile.mkdtemp())
    business = root / "business"
    business.mkdir()
    dynamic = root / "dynamic"
    dynamic.mkdir()
    inst = {
        "business": {
            "compose": str(business / "compose.yaml"),
            "env": str(business / ".env"),
            "project": "nopeus-business",
        },
        "dashboard": {"port": 8081, "public_url": ""},
    }
    state = cli.default_setup()
    calls = {"caddy": False, "dashboard": False, "public_url": ""}
    cli.public_ip = lambda: "203.0.113.10"
    cli.resolve_domain = lambda domain: resolved
    cli.wait_for_dns = lambda domain, address: (resolved, front_proxy)
    cli.port_available = lambda port: not port_busy
    cli.detect_coolify_traefik = lambda: (
        {
            "container": "coolify-proxy",
            "network": "coolify",
            "dynamic_dir": dynamic,
            "resolver": "letsencrypt",
        }
        if proxy
        else None
    )
    cli.ensure_dashboard = lambda inst: calls.__setitem__("dashboard", True)
    cli.start_caddy = lambda inst: calls.__setitem__("caddy", True)
    cli.verify_https = lambda url, attempts=36: True

    def fake_set_public_url(root, inst, url):
        inst["dashboard"]["public_url"] = url
        calls["public_url"] = url

    cli.set_public_url = fake_set_public_url
    cli.setup_input = lambda label, default="": "dash.example.com"
    answers = iter(confirms)
    cli.setup_confirm = lambda label, default=False: next(answers, default)
    with contextlib.redirect_stdout(io.StringIO()):
        result = cli.setup_domain(root, inst, state)
    return result, root, state, calls


import contextlib
import io

# DNS waits for an explicit confirmation, then checks exactly once.
sequence = iter([["198.51.100.20"], ["203.0.113.10"]])
cli.resolve_domain = lambda domain: next(sequence)
cli.setup_input = lambda label, default="": "yes"
with contextlib.redirect_stdout(io.StringIO()) as output:
    resolved, front_proxy = cli.wait_for_dns("dash.example.com", "203.0.113.10")
assert resolved == ["203.0.113.10"]
assert front_proxy is False
assert "DNS now resolves to 203.0.113.10" in output.getvalue()

# A missing record also waits for confirmation.
sequence = iter([[], ["203.0.113.10"]])
cli.resolve_domain = lambda domain: next(sequence)
cli.setup_input = lambda label, default="": "yes"
with contextlib.redirect_stdout(io.StringIO()):
    resolved, front_proxy = cli.wait_for_dns("dash.example.com", "203.0.113.10")
assert resolved == ["203.0.113.10"]
assert front_proxy is False

# A check that is still wrong reports it and asks again.
sequence = iter([["198.51.100.20"], ["198.51.100.20"], ["203.0.113.10"]])
answers = iter(["yes", "yes"])
cli.resolve_domain = lambda domain: next(sequence)
cli.setup_input = lambda label, default="": next(answers)
with contextlib.redirect_stdout(io.StringIO()) as output:
    resolved, front_proxy = cli.wait_for_dns("dash.example.com", "203.0.113.10")
assert resolved == ["203.0.113.10"]
assert "Not updated yet" in output.getvalue()

# An intentional front proxy is still supported at the confirmation prompt.
cli.resolve_domain = lambda domain: ["198.51.100.20"]
cli.setup_input = lambda label, default="": "proxy"
with contextlib.redirect_stdout(io.StringIO()):
    resolved, front_proxy = cli.wait_for_dns("dash.example.com", "203.0.113.10")
assert resolved == ["198.51.100.20"]
assert front_proxy is True

# A confirmed front proxy can use the existing Coolify route.
result, root, state, calls = run_setup_case(
    resolved=["198.51.100.20"],
    port_busy=True,
    proxy=True,
    confirms=[],
    front_proxy=True,
)
assert result is True
assert state["completed"] is True
assert (root / "business" / "compose.proxy.yaml").is_file()
assert (root / "dynamic" / "nopeus-nopeus-business.yaml").is_file()
assert calls["dashboard"] and calls["public_url"] == "https://dash.example.com"

# A matching DNS record with Coolify on 80/443 uses Coolify automatically.
result, root, state, calls = run_setup_case(
    resolved=["203.0.113.10"], port_busy=True, proxy=True, confirms=[]
)
assert result is True
assert (root / "dynamic" / "nopeus-nopeus-business.yaml").is_file()
assert not calls["caddy"]

# An unrecognized busy proxy pauses unless the operator says it is ready.
result, root, state, calls = run_setup_case(
    resolved=["203.0.113.10"], port_busy=True, proxy=False, confirms=[False]
)
assert result is False
assert state["step"] == cli.SETUP_DOMAIN
assert not calls["caddy"]

# A manually configured proxy can be used without a managed route.
result, root, state, calls = run_setup_case(
    resolved=["203.0.113.10"], port_busy=True, proxy=False, confirms=[True]
)
assert result is True
assert calls["public_url"] == "https://dash.example.com"
assert not calls["caddy"]
assert not (root / "business" / "compose.proxy.yaml").exists()

# Free ports use the managed Caddy proxy.
result, root, state, calls = run_setup_case(
    resolved=["203.0.113.10"], port_busy=False, proxy=False, confirms=[]
)
assert result is True
assert calls["caddy"]
assert (root / "business" / "Caddyfile").is_file()
assert not (root / "business" / "compose.proxy.yaml").exists()
print("setup validation ok")
PY

echo "unified setup tests passed"
