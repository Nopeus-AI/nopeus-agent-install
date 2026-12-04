#!/usr/bin/env bash
set -euo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=unified-fixture.sh
source "$repo/test/unified-fixture.sh"

work="$(mktemp -d)"
root="$work/install"
port="$(free_port)"
token="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
mkdir -p "$root/secrets" "$root/updater" "$root/backups" "$root/agent" "$root/business"
printf '%s\n' "$token" >"$root/secrets/updater-token"
chmod 600 "$root/secrets/updater-token"
: >"$root/agent/compose.yaml"; : >"$root/agent/.env"
: >"$root/business/compose.yaml"; : >"$root/business/.env"
cat >"$root/nopeus" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$FAKE_CLI_LOG"
case "$1" in
  status)
    printf '{\n  "ok": true,\n  "release": "test-release",\n  "services": [],\n  "last_backup": null,\n  "last_check": null\n}\n' ;;
  update)
    if [[ "${2:-}" == "--check" ]]; then
      printf '{\n  "current_release": "test-release",\n  "available_release": "test-release",\n  "update_available": false,\n  "compatible": true,\n  "notes": [],\n  "checked_at": "2026-12-04T00:00:00Z"\n}\n'
    else
      for step in backup pull dashboard agent health; do
        printf 'NOPEUS_STEP %s running\n' "$step" >&2
        sleep 0.2
        printf 'NOPEUS_STEP %s succeeded\n' "$step" >&2
      done
      printf '{\n  "ok": true,\n  "updated": true,\n  "release": "test-release",\n  "backup": "/tmp/backup"\n}\n'
    fi ;;
  rollback)
    printf '{\n  "ok": true,\n  "release": "old-release",\n  "database": "not rolled back"\n}\n' ;;
  *) printf 'unexpected fake CLI call: %s\n' "$*" >&2; exit 2 ;;
esac
EOF
chmod +x "$root/nopeus"
export FAKE_CLI_LOG="$work/cli.log"
: >"$FAKE_CLI_LOG"

updater_pid=""
cleanup() {
  if [[ -n "$updater_pid" ]]; then
    kill "$updater_pid" >/dev/null 2>&1 || true
    wait "$updater_pid" 2>/dev/null || true
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT

export NOPEUS_INSTALL_ROOT="$root"
export NOPEUS_CLI="$root/nopeus"
export NOPEUS_UPDATER_TOKEN_FILE="$root/secrets/updater-token"
export NOPEUS_UPDATER_BIND=127.0.0.1
export NOPEUS_UPDATER_PORT="$port"
export NOPEUS_UPDATER_AUDIT_LOG="$root/updater-audit.log"
python3 "$repo/unified/updater/nopeus-updater.py" >"$work/updater.out" 2>"$work/updater.err" &
updater_pid=$!

ready=false
for _ in $(seq 1 50); do
  if curl --silent --fail --max-time 1 -H "Authorization: Bearer $token" \
    "http://127.0.0.1:$port/v1/status" >/dev/null 2>&1; then
    ready=true
    break
  fi
  sleep 0.1
done
if [[ "$ready" != true ]]; then
  echo 'updater did not start' >&2
  cat "$work/updater.err" >&2
  exit 1
fi

status_code() {
  curl --silent --output "$work/body.json" --write-out '%{http_code}' "$@"
}

code="$(status_code "http://127.0.0.1:$port/v1/status")"
[[ "$code" == 401 ]] || { echo "unauthenticated status returned $code" >&2; exit 1; }
code="$(status_code -H 'Authorization: Bearer wrong-token' "http://127.0.0.1:$port/v1/status")"
[[ "$code" == 401 ]] || { echo "wrong token returned $code" >&2; exit 1; }
code="$(status_code -H "Authorization: Bearer $token" "http://127.0.0.1:$port/v1/status")"
[[ "$code" == 200 ]] || { echo "authenticated status returned $code" >&2; exit 1; }
python3 - "$work/body.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data['ok'] is True
assert data['release'] == 'test-release'
print('updater auth/status ok')
PY

# The dashboard client sends an empty JSON object, not an empty body.
code="$(status_code -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' -d '{}' "http://127.0.0.1:$port/v1/check")"
[[ "$code" == 200 ]] || { echo "check with {} returned $code" >&2; cat "$work/body.json" >&2; exit 1; }
python3 - "$work/body.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data['compatible'] is True
print('updater check contract ok')
PY

code="$(status_code -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' -d '{"x":1}' "http://127.0.0.1:$port/v1/check")"
[[ "$code" == 400 ]] || { echo "check with arbitrary body returned $code" >&2; exit 1; }
code="$(status_code -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' -d '{"foo":1}' "http://127.0.0.1:$port/v1/update")"
[[ "$code" == 400 ]] || { echo "update with arbitrary body returned $code" >&2; exit 1; }
code="$(status_code -H "Authorization: Bearer $token" "http://127.0.0.1:$port/v1/exec")"
[[ "$code" == 404 ]] || { echo "arbitrary endpoint returned $code" >&2; exit 1; }
code="$(status_code -H "Authorization: Bearer $token" "http://127.0.0.1:$port/v1/jobs/not-a-job")"
[[ "$code" == 404 ]] || { echo "invalid job id returned $code" >&2; exit 1; }

# Start an update, then verify the busy response and the job progress.
code="$(status_code -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' -d '{"confirm":true}' "http://127.0.0.1:$port/v1/update")"
[[ "$code" == 202 ]] || { echo "update start returned $code" >&2; cat "$work/body.json" >&2; exit 1; }
job_id="$(python3 - "$work/body.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data.get('job_id') == data.get('id')
print(data['job_id'])
PY
)"
[[ "$job_id" =~ ^upd_ ]] || { echo "bad job id: $job_id" >&2; exit 1; }
code="$(status_code -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' -d '{"confirm":true}' "http://127.0.0.1:$port/v1/update")"
[[ "$code" == 409 ]] || { echo "second update returned $code" >&2; exit 1; }

state=""
for _ in $(seq 1 100); do
  code="$(status_code -H "Authorization: Bearer $token" "http://127.0.0.1:$port/v1/jobs/$job_id")"
  [[ "$code" == 200 ]] || { echo "job poll returned $code" >&2; cat "$work/body.json" >&2; exit 1; }
  state="$(python3 - "$work/body.json" <<'PY'
import json, sys
print(json.load(open(sys.argv[1])).get('state',''))
PY
)"
  [[ "$state" == running || "$state" == queued ]] || break
  sleep 0.1
done
[[ "$state" == succeeded ]] || { echo "job ended in state $state" >&2; cat "$work/body.json" >&2; exit 1; }
python3 - "$work/body.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
names = [item['name'] for item in data['steps']]
for name in ('backup', 'pull', 'dashboard', 'agent', 'health'):
    assert name in names, data
assert all(item['state'] == 'succeeded' for item in data['steps']), data
print('updater job contract ok')
PY

grep -Fq 'update --yes --json' "$FAKE_CLI_LOG"
if grep -Fq "$token" "$root/updater-audit.log"; then
  echo 'updater audit log contains the token' >&2
  exit 1
fi
grep -Fq '"action":"request"' "$root/updater-audit.log"
grep -Fq '"action":"update.finish"' "$root/updater-audit.log"

# A public bind must be refused before the server starts.
set +e
NOPEUS_UPDATER_BIND=0.0.0.0 timeout 3 python3 "$repo/unified/updater/nopeus-updater.py" >"$work/public.out" 2>"$work/public.err"
public_rc=$?
set -e
[[ "$public_rc" -ne 0 && "$public_rc" -ne 124 ]] || { echo 'updater accepted a public bind' >&2; exit 1; }
grep -Fq 'Refusing to bind the updater' "$work/public.err"

echo 'unified updater tests passed'
