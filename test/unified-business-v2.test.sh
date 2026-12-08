#!/usr/bin/env bash
# Business v2 compose, environment generation and v1 -> v2 upgrade path.
set -euo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=unified-fixture.sh
source "$repo/test/unified-fixture.sh"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/bin" "$work/release"
cp "$repo/unified/compose.agent.yaml" "$work/release/compose.agent.yaml"
cp "$repo/unified/compose.business.yaml" "$work/release/compose.business.yaml"

# The installer path must carry the same database bootstrap, v2 environment and
# SQLite migration hook as the lifecycle CLI.
grep -Fq 'CREATE DATABASE nopeus_business OWNER' "$repo/unified/install.sh"
grep -Fq 'DATABASE_URL=$business_database_url' "$repo/unified/install.sh"
grep -Fq 'BUSINESS_VAULT_SECRET=$business_vault_secret' "$repo/unified/install.sh"
grep -Fq 'BUSINESS_TRUST_PROXY=1' "$repo/unified/install.sh"
grep -Fq 'node dist/migrate-sqlite.js --sqlite /data/business.sqlite3' "$repo/unified/install.sh"
python3 - "$repo/unified/release-manifest.example.json" "$work/release/release-manifest.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding='utf-8'))
json.dump(data, open(sys.argv[2], 'w', encoding='utf-8'), indent=2)
PY

root="$work/install"
bin="$work/bin"
write_unified_fixture "$root" "$bin"

legacy_image='ghcr.io/nopeus-ai/nopeus-business-dashboard@sha256:f51d11581e3dc2ea9d50115d998a8ad29535207d2314e08ea21bf991cdc4f59a'
vault='abababababababababababababababababababababababababababababababab'
postgres_password='cccccccccccccccccccccccc'
cat >"$root/agent/.env" <<EOF
NOPEUS_IMAGE_DASHBOARD=$legacy_image
NOPEUS_AGENT_TOKEN=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
NOPEUS_VAULT_SECRET=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
POSTGRES_PASSWORD=$postgres_password
POSTGRES_DB=nopeus_agent
POSTGRES_USER=nopeus
CHANNEL_AUTH_TOKEN=dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
EOF
cat >"$root/business/.env" <<EOF
NOPEUS_IMAGE_DASHBOARD=$legacy_image
NOPEUS_AGENT_NETWORK=nopeus-unified-test-agent_internal
BUSINESS_AGENT_URL=http://core:4000
BUSINESS_AGENT_TOKEN=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
BUSINESS_VAULT_SECRET=$vault
BUSINESS_TRUST_PROXY=1
BUSINESS_BIND_ADDRESS=127.0.0.1
BUSINESS_BIND_PORT=8080
EOF
python3 - "$root/installation.json" "$legacy_image" <<'PY'
import json, sys
path, legacy = sys.argv[1:]
data = json.load(open(path, encoding='utf-8'))
data['release'] = '2026.12.31-pilot'
data['images']['dashboard'] = legacy
data['images'].pop('dashboard_legacy', None)
json.dump(data, open(path, 'w', encoding='utf-8'), indent=2)
PY

cat >"$bin/docker" <<'EOF'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$FAKE_DOCKER_LOG"
cmd="$*"
case "$cmd" in
  "compose version") printf 'Docker Compose version v2.39.0\n' ;;
  "info") printf 'Server Version: test\n' ;;
  "info --format {{.OSType}}") printf 'linux\n' ;;
  "info --format {{.Architecture}}") printf 'x86_64\n' ;;
  *"exec -T postgres psql -U nopeus -d postgres -tAc SELECT 1 FROM pg_database"*) printf '0\n' ;;
  *"exec -T postgres psql -U nopeus -d postgres -tAc CREATE DATABASE"*) exit 0 ;;
  *"exec -T postgres psql -U nopeus -d nopeus_business -tAc SELECT 1"*) printf '1\n' ;;
  *"exec -T postgres psql -U nopeus -d nopeus_business -tAc SELECT CASE WHEN to_regclass('public.bus_users')"*) printf '0\n' ;;
  *"exec -T postgres psql -U nopeus -d nopeus_business -tAc SELECT CASE WHEN to_regclass('public.bus_org_settings')"*) printf '0\n' ;;
  *"exec -T postgres psql"*) printf '1\n' ;;
  *"exec -T postgres sh -ec pg_dump"*) exit 0 ;;
  *"exec -T postgres pg_restore --list"*) exit 0 ;;
  *"exec -T dashboard node -e"*) exit 0 ;;
  *"migrate-sqlite.js"*) printf '{"users":3,"groups":1,"group_members":2,"org_settings":1,"scim_tokens":0,"company_apps":2,"audit_rows":4}\n' ;;
  *"--entrypoint sh"*"business.sqlite3"*) exit 0 ;;
  *"--entrypoint tar"*) exit 0 ;;
  "volume inspect "*) exit 0 ;;
  "volume ls "*) exit 0 ;;
  "image inspect "*) exit 0 ;;
  "image rm "*) exit 0 ;;
  "compose "*" pull") exit 0 ;;
  "compose "*" ps --services --status running") exit 0 ;;
  "compose "*" ps --all --format json") cat <<'JSON'
[{"ID":"1","Name":"agent-postgres-1","Service":"postgres","State":"running","Health":"healthy","Image":"postgres"},
 {"ID":"2","Name":"agent-sandbox-1","Service":"sandbox","State":"running","Health":"healthy","Image":"sandbox"},
 {"ID":"3","Name":"agent-browser-1","Service":"browser-pool","State":"running","Health":"healthy","Image":"browser"},
 {"ID":"4","Name":"agent-channel-1","Service":"channel-gateway","State":"running","Health":"healthy","Image":"gateway"},
 {"ID":"5","Name":"agent-media-1","Service":"media","State":"running","Health":"healthy","Image":"media"},
 {"ID":"6","Name":"agent-apps-1","Service":"apps-runtime","State":"running","Health":"healthy","Image":"apps"},
 {"ID":"7","Name":"agent-core-1","Service":"core","State":"running","Health":"healthy","Image":"core"},
 {"ID":"8","Name":"business-dashboard-1","Service":"dashboard","State":"running","Health":"healthy","Image":"business-v2"}]
JSON
    ;;
  "compose "*" config -q") exit 0 ;;
  "compose "*" up "*) exit 0 ;;
  "compose "*" stop "*) exit 0 ;;
  "compose "*" exec -T "*) exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$bin/docker"
export PATH="$bin:$PATH"
export FAKE_DOCKER_LOG="$work/docker.log"
: >"$FAKE_DOCKER_LOG"

if ! "$repo/unified/nopeus" --install-root "$root" upgrade --manifest "$work/release/release-manifest.json" --yes >"$work/update.out" 2>"$work/update.err"; then
  echo 'upgrade command failed' >&2
  cat "$work/update.out" >&2
  cat "$work/update.err" >&2
  exit 1
fi

if grep -Fq "$postgres_password" "$work/update.out" "$work/update.err"; then
  echo 'upgrade output leaked POSTGRES_PASSWORD' >&2
  exit 1
fi

python3 - "$root/business/.env" "$root/installation.json" "$vault" "$repo/unified/release-manifest.example.json" <<'PY'
import json, re, sys
env_path, inst_path, vault, manifest_path = sys.argv[1:]
env = {}
for line in open(env_path, encoding='utf-8'):
    line = line.strip()
    if line and not line.startswith('#') and '=' in line:
        key, value = line.split('=', 1)
        env[key] = value
assert env['DATABASE_URL'] == 'postgres://nopeus:cccccccccccccccccccccccc@postgres:5432/nopeus_business', env
assert env['BUSINESS_VAULT_SECRET'] == vault, env
assert len(vault) == 64 and re.fullmatch(r'[0-9a-f]{64}', vault), vault
assert env['BUSINESS_TRUST_PROXY'] == '1', env
assert env['NOPEUS_IMAGE_DASHBOARD'].endswith('nopeus-business-v2@sha256:90d17686e1b1b012082113cf5253551c310ba7aedde9594dbbd9db3ca9a651e1'), env
assert env['NOPEUS_IMAGE_DASHBOARD_LEGACY'].endswith('nopeus-business-dashboard@sha256:f51d11581e3dc2ea9d50115d998a8ad29535207d2314e08ea21bf991cdc4f59a'), env

manifest = json.load(open(manifest_path, encoding='utf-8'))
inst = json.load(open(inst_path, encoding='utf-8'))
assert inst['images']['dashboard'] == manifest['images']['dashboard'], inst['images']
assert inst['release'] == manifest['release'], inst['release']
print('v2 environment and installation images ok')
PY

grep -Fq 'CREATE DATABASE nopeus_business' "$FAKE_DOCKER_LOG"
grep -Fq 'dist/migrate-sqlite.js --sqlite /data/business.sqlite3' "$FAKE_DOCKER_LOG"
grep -Fq -- '--network nopeus-unified-test-agent_internal' "$FAKE_DOCKER_LOG"
grep -Fq -- '-v nopeus-unified-test-business_dashboard-data:/data:ro' "$FAKE_DOCKER_LOG"
grep -Fq -- '--user 0 ' "$FAKE_DOCKER_LOG"
grep -Fq 'node dist/migrate-sqlite.js' "$FAKE_DOCKER_LOG"
grep -Fq 'NOPEUS_IMAGE_DASHBOARD=ghcr.io/nopeus-ai/nopeus-business-v2@sha256:' "$root/business/.env"
grep -Fq 'DATABASE_URL: ${DATABASE_URL:?Set DATABASE_URL}' "$root/business/compose.yaml"
grep -Fq 'nopeus-business-v2@sha256:90d17686' "$root/business/compose.yaml"
# Channel gateway routing and mail transports are part of the managed Business
# v2 environment, with safe defaults and no baked-in secrets.
grep -Fq 'BUSINESS_CHANNEL_GATEWAY_URL: ${BUSINESS_CHANNEL_GATEWAY_URL:-http://channel-gateway:4002}' "$root/business/compose.yaml"
grep -Fq 'NIGHTMAIL_API_KEY: ${NIGHTMAIL_API_KEY:-}' "$root/business/compose.yaml"
grep -Fq 'NIGHTMAIL_API_KEY_FILE: ${NIGHTMAIL_API_KEY_FILE:-}' "$root/business/compose.yaml"
grep -Fq 'NIGHTMAIL_FROM: "${NIGHTMAIL_FROM:-Nopeus Business <no-reply@nopeus.xyz>}"' "$root/business/compose.yaml"
grep -Fq 'NIGHTMAIL_BASE_URL: ${NIGHTMAIL_BASE_URL:-https://nightmail.dev}' "$root/business/compose.yaml"
grep -Fq 'SMTP_HOST: ${SMTP_HOST:-}' "$root/business/compose.yaml"
grep -Fq 'SMTP_PORT: ${SMTP_PORT:-587}' "$root/business/compose.yaml"
grep -Fq 'SMTP_USER: ${SMTP_USER:-}' "$root/business/compose.yaml"
grep -Fq 'SMTP_PASS: ${SMTP_PASS:-}' "$root/business/compose.yaml"
grep -Fq 'SMTP_FROM: ${SMTP_FROM:-}' "$root/business/compose.yaml"

# A fresh vault secret is 64 hex characters and is stored mode 0600.
fresh="$work/fresh"
mkdir -p "$fresh/secrets" "$fresh/business"
: >"$fresh/business/.env"
python3 - "$repo/unified/nopeus" "$fresh" <<'PY'
import importlib.machinery, importlib.util, pathlib, re, sys, tempfile
loader = importlib.machinery.SourceFileLoader('nopeus_cli', sys.argv[1])
spec = importlib.util.spec_from_loader(loader.name, loader)
cli = importlib.util.module_from_spec(spec)
loader.exec_module(cli)
root = pathlib.Path(sys.argv[2])
inst = {'business': {'env': str(root / 'business' / '.env')}}
value = cli.ensure_business_vault_secret(root, inst)
assert re.fullmatch(r'[0-9a-f]{64}', value), value
assert value == cli.ensure_business_vault_secret(root, inst), 'vault secret was not preserved'
secret = root / 'secrets' / 'business-vault-secret'
assert secret.is_file() and (secret.stat().st_mode & 0o777) == 0o600, oct(secret.stat().st_mode)
assert cli.business_database_url('nopeus', 'p@ss/word') == 'postgres://nopeus:p%40ss%2Fword@postgres:5432/nopeus_business'
print('vault generation ok')
PY

echo 'unified business v2 tests passed'
