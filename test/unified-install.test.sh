#!/usr/bin/env bash
set -euo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=unified-fixture.sh
source "$repo/test/unified-fixture.sh"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
real_docker="$(command -v docker || true)"
mkdir -p "$work/bin"
cat >"$work/bin/docker" <<'EOF'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$FAKE_DOCKER_LOG"
case "$*" in
  "compose version") printf 'Docker Compose version v2.39.0\n' ;;
  "info") printf 'Server Version: test\n' ;;
  "info --format {{.OSType}}") printf 'linux\n' ;;
  "info --format {{.Architecture}}") printf 'x86_64\n' ;;
  ps\ -aq\ --filter\ *) exit 0 ;;
  volume\ inspect\ *) exit 1 ;;
  network\ inspect\ *) exit 1 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH"
export FAKE_DOCKER_LOG="$work/docker.log"
port="$(free_port)"

# help works without touching Docker
"$repo/unified/install.sh" --help >"$work/help.out"
grep -Fq 'Usage: sudo bash unified/install.sh' "$work/help.out"

# Under `curl | bash` the installer itself is on stdin. A Docker exec that
# inherits stdin drains the remaining script and ends the run with success
# before the launcher, summary and setup wizard. Keep stdin detached.
mapfile -t unguarded_exec < <(
  grep -nE '(^|[[:space:]])exec[[:space:]]+-T([[:space:]]|$)' "$repo/unified/install.sh" \
    | grep -v '</dev/null' || true
)
if ((${#unguarded_exec[@]})); then
  echo 'Docker exec inherits the installer stdin; add </dev/null:' >&2
  printf '  %s\n' "${unguarded_exec[@]}" >&2
  exit 1
fi
grep -Fq '"$install_root/nopeus" setup </dev/tty' "$repo/unified/install.sh" || {
  echo 'the installer does not attach the setup wizard to the terminal' >&2
  exit 1
}

# A repair must read existing secrets, not silently rotate them.
install_root="$work/secret-root"
mkdir -p "$install_root/secrets"
printf 'existing-secret-value\n' >"$install_root/secrets/agent-token"
chmod 600 "$install_root/secrets/agent-token"
eval "$(sed -n '/^read_secret()/,/^}/p' "$repo/unified/install.sh")"
[[ "$(read_secret agent-token)" == 'existing-secret-value' ]] || {
  echo 'read_secret did not return the existing secret' >&2
  exit 1
}
unset install_root

# dry run plans the install and writes nothing
root="$work/not-created"
bin="$work/launchers"
mkdir -p "$bin"
: >"$FAKE_DOCKER_LOG"
NOPEUS_INSTALL_ROOT="$root" NOPEUS_BIN_DIR="$bin" NOPEUS_SKIP_SYSTEMD=1 \
  "$repo/unified/install.sh" --dry-run --no-updater \
  --agent-project nopeus-test-agent-dry --business-project nopeus-test-biz-dry \
  --port "$port" >"$work/dry.out"
grep -Fq 'Nopeus unified installer dry run' "$work/dry.out"
grep -Fq 'Dashboard URL:' "$work/dry.out"
grep -Fq 'Host updater:       disabled' "$work/dry.out"
[[ ! -e "$root" ]] || { echo 'dry run created the install root' >&2; exit 1; }
if grep -Eq 'compose .* (up|create|pull|down)|volume rm|image rm' "$FAKE_DOCKER_LOG"; then
  echo 'dry run issued a mutating Docker command' >&2
  cat "$FAKE_DOCKER_LOG" >&2
  exit 1
fi

# a managed launcher can be replaced
printf '#!/usr/bin/env bash\n# Nopeus unified managed launcher\n' >"$bin/nopeus"
chmod +x "$bin/nopeus"
NOPEUS_INSTALL_ROOT="$root" NOPEUS_BIN_DIR="$bin" NOPEUS_SKIP_SYSTEMD=1 \
  "$repo/unified/install.sh" --dry-run --no-updater \
  --agent-project nopeus-test-agent-dry --business-project nopeus-test-biz-dry \
  --port "$port" >"$work/managed.out"
grep -Fq 'Existing install:   fresh' "$work/managed.out"

# an unrelated launcher is refused
printf '#!/bin/sh\necho unrelated\n' >"$bin/nopeus"
chmod +x "$bin/nopeus"
if NOPEUS_INSTALL_ROOT="$root" NOPEUS_BIN_DIR="$bin" NOPEUS_SKIP_SYSTEMD=1 \
  "$repo/unified/install.sh" --dry-run --no-updater \
  --agent-project nopeus-test-agent-dry --business-project nopeus-test-biz-dry \
  --port "$port" >"$work/refuse.out" 2>&1; then
  echo 'unrelated launcher was accepted' >&2
  exit 1
fi
grep -Fq 'Refusing to replace unrelated command' "$work/refuse.out"

# a partial installer-owned root is recoverable; an unrelated non-empty root is not
bin2="$work/launchers2"
mkdir -p "$bin2"
printf '#!/usr/bin/env bash\n# Nopeus unified managed launcher\n' >"$bin2/nopeus"
chmod +x "$bin2/nopeus"
partial="$work/partial"
mkdir -p "$partial"
printf '# Nopeus unified installation\n' >"$partial/.nopeus-managed"
NOPEUS_INSTALL_ROOT="$partial" NOPEUS_BIN_DIR="$bin2" NOPEUS_SKIP_SYSTEMD=1 \
  "$repo/unified/install.sh" --dry-run --no-updater \
  --agent-project nopeus-test-agent-dry --business-project nopeus-test-biz-dry \
  --port "$port" >"$work/partial.out"
grep -Fq 'Existing install:   repair a partial install' "$work/partial.out"

# An existing install reuses its manifest and reports the exact plan.
existing="$work/existing"
existing_bin="$work/existing-bin"
write_unified_fixture "$existing" "$existing_bin"
NOPEUS_INSTALL_ROOT="$existing" NOPEUS_BIN_DIR="$existing_bin" NOPEUS_SKIP_SYSTEMD=1 \
  "$repo/unified/install.sh" --dry-run --no-updater >"$work/existing.out"
grep -Fq 'Existing install:   reuse recorded secrets and data' "$work/existing.out"

unrelated="$work/unrelated"
mkdir -p "$unrelated"
printf 'not ours\n' >"$unrelated/notes.txt"
if NOPEUS_INSTALL_ROOT="$unrelated" NOPEUS_BIN_DIR="$bin2" NOPEUS_SKIP_SYSTEMD=1 \
  "$repo/unified/install.sh" --dry-run --no-updater \
  --agent-project nopeus-test-agent-dry --business-project nopeus-test-biz-dry \
  --port "$port" >"$work/unrelated.out" 2>&1; then
  echo 'unrelated non-empty install root was accepted' >&2
  exit 1
fi
grep -Fq 'Refusing to install into non-empty unrelated directory' "$work/unrelated.out"

# Compose templates render with pinned images, private Agent services and one
# loopback dashboard port. This uses the Compose binary but not the daemon.
if [[ -n "$real_docker" ]] && "$real_docker" compose version >/dev/null 2>&1; then
  envdir="$work/env"
  mkdir -p "$envdir"
  cat >"$envdir/agent.env" <<'EOF'
NOPEUS_AGENT_TOKEN=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
NOPEUS_VAULT_SECRET=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
POSTGRES_PASSWORD=cccccccccccccccccccccccc
POSTGRES_DB=nopeus_agent
POSTGRES_USER=nopeus
CHANNEL_AUTH_TOKEN=dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
CHANNEL_AUTH_URL=http://dashboard:8080/api/internal/channel-authorize
EOF
  cat >"$envdir/business.env" <<'EOF'
NOPEUS_IMAGE_DASHBOARD=ghcr.io/nopeus-ai/nopeus-business-v2@sha256:90d17686e1b1b012082113cf5253551c310ba7aedde9594dbbd9db3ca9a651e1
NOPEUS_IMAGE_DASHBOARD_LEGACY=ghcr.io/nopeus-ai/nopeus-business-dashboard@sha256:f51d11581e3dc2ea9d50115d998a8ad29535207d2314e08ea21bf991cdc4f59a
NOPEUS_AGENT_NETWORK=nopeus-agent-v1_internal
DATABASE_URL=postgres://nopeus:cccccccccccccccccccccccc@postgres:5432/nopeus_business
BUSINESS_VAULT_SECRET=ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
BUSINESS_AGENT_URL=http://core:4000
BUSINESS_AGENT_TOKEN=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
BUSINESS_CHANNEL_AUTH_TOKEN=dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
BUSINESS_PUBLIC_URL=https://dash.example.com
BUSINESS_COOKIE_SECURE=1
BUSINESS_BIND_ADDRESS=127.0.0.1
BUSINESS_BIND_PORT=8080
BUSINESS_UPDATER_URL=http://host.docker.internal:18775
BUSINESS_UPDATER_TOKEN=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
BUSINESS_MAIL_GATEWAY_URL=
BUSINESS_CHANNEL_GATEWAY_URL=http://channel-gateway:4003
NIGHTMAIL_API_KEY=nm-test-key
NIGHTMAIL_API_KEY_FILE=
NIGHTMAIL_FROM=Nopeus Test <test@example.com>
NIGHTMAIL_BASE_URL=https://nightmail.example
SMTP_HOST=smtp.example.com
SMTP_PORT=2525
SMTP_USER=mailer
SMTP_PASS=smtp-test-secret
SMTP_FROM=ops@example.com
NOPEUS_UPDATER_HOST=172.18.0.1
EOF
  "$real_docker" compose --env-file "$envdir/agent.env" -f "$repo/unified/compose.agent.yaml" config --format json >"$work/agent.json"
  "$real_docker" compose --env-file "$envdir/business.env" -f "$repo/unified/compose.business.yaml" config --format json >"$work/business.json"
  "$real_docker" compose --env-file "$envdir/business.env" -f "$repo/unified/compose.business.yaml" --profile legacy-mail-gateway config --format json >"$work/business-legacy.json"
  python3 - "$work/agent.json" "$work/business.json" "$work/business-legacy.json" <<'PY'
import json, sys
agent = json.load(open(sys.argv[1]))
business = json.load(open(sys.argv[2]))
legacy = json.load(open(sys.argv[3]))
for name, service in agent['services'].items():
    assert not service.get('ports'), f'Agent service {name} publishes a host port'
    assert '@sha256:' in service['image'], f'Agent service {name} is not digest-pinned'
for name in ('postgres', 'sandbox', 'browser-pool', 'channel-gateway', 'media', 'apps-runtime', 'core'):
    assert name in agent['services'], name
    assert any(opt == 'no-new-privileges:true' for opt in agent['services'][name].get('security_opt', [])), name
apps = agent['services']['apps-runtime']
assert apps['environment']['APPS_RUNTIME_PORT'] == '4050', apps['environment']
assert apps['environment']['APPS_RUNTIME_TOKEN'] == agent['services']['core']['environment']['NOPEUS_AGENT_TOKEN'], apps['environment']
assert apps.get('pids_limit') == 128, apps.get('pids_limit')
assert int(apps.get('mem_limit')) == 512 * 1024 * 1024, apps.get('mem_limit')
assert set(apps['networks']) >= {'internal', 'egress'}, apps['networks']
assert apps.get('init') is True, apps.get('init')
assert apps.get('restart') == 'unless-stopped', apps.get('restart')
sandbox = agent['services']['sandbox']
assert sandbox['environment']['SANDBOX_EXEC_LANDLOCK'] == '1', sandbox['environment']
assert sandbox.get('pids_limit') == 256, sandbox.get('pids_limit')
assert int(sandbox.get('mem_limit')) == 2 * 1024 * 1024 * 1024, sandbox.get('mem_limit')
core_env = agent['services']['core']['environment']
assert core_env['APPS_RUNTIME_URL'] == 'http://apps-runtime:4050', core_env
assert core_env['APPS_RUNTIME_TOKEN'] == agent['services']['apps-runtime']['environment']['APPS_RUNTIME_TOKEN'], core_env
assert 'apps-runtime' in agent['services']['core']['depends_on'], agent['services']['core']['depends_on']

dashboard = business['services']['dashboard']
env = dashboard['environment']
assert dashboard['image'].endswith('nopeus-business-v2@sha256:90d17686e1b1b012082113cf5253551c310ba7aedde9594dbbd9db3ca9a651e1'), dashboard['image']
assert not dashboard.get('command') and not dashboard.get('entrypoint'), dashboard
assert env['NODE_ENV'] == 'production', env
assert env['PORT'] == '8080', env
assert env['BUSINESS_HOST'] == '0.0.0.0', env
assert env['BUSINESS_WEB_DIST'] == '/app/web/dist', env
assert env['DATABASE_URL'] == 'postgres://nopeus:cccccccccccccccccccccccc@postgres:5432/nopeus_business', env
assert env['BUSINESS_VAULT_SECRET'].startswith('ffffffff'), env
assert env['BUSINESS_AUTO_MIGRATE'] == '1', env
assert env['BUSINESS_MAIL_GATEWAY_URL'] == '', env
assert env['BUSINESS_CHANNEL_GATEWAY_URL'] == 'http://channel-gateway:4003', env
assert env['NIGHTMAIL_API_KEY'] == 'nm-test-key', env
assert env['NIGHTMAIL_API_KEY_FILE'] == '', env
assert env['NIGHTMAIL_FROM'] == 'Nopeus Test <test@example.com>', env
assert env['NIGHTMAIL_BASE_URL'] == 'https://nightmail.example', env
assert env['SMTP_HOST'] == 'smtp.example.com', env
assert env['SMTP_PORT'] == '2525', env
assert env['SMTP_USER'] == 'mailer', env
assert env['SMTP_PASS'] == 'smtp-test-secret', env
assert env['SMTP_FROM'] == 'ops@example.com', env
assert env['APPS_RUNTIME_URL'] == 'http://apps-runtime:4050', env
assert env['APPS_RUNTIME_TOKEN'] == env['BUSINESS_AGENT_TOKEN'], env
assert env['BUSINESS_TRUST_PROXY'] == '1', env
assert len(dashboard['ports']) == 1, dashboard['ports']
assert dashboard['ports'][0]['host_ip'] == '127.0.0.1', dashboard['ports']
assert set(dashboard['networks']) >= {'agent-internal', 'egress'}, dashboard['networks']
assert not dashboard.get('volumes'), dashboard.get('volumes')
assert dashboard.get('pids_limit') == 256, dashboard.get('pids_limit')
assert int(dashboard.get('mem_limit')) == 512 * 1024 * 1024, dashboard.get('mem_limit')
assert dashboard.get('init') is True, dashboard.get('init')
assert dashboard.get('restart') == 'unless-stopped', dashboard.get('restart')
assert any(opt == 'no-new-privileges:true' for opt in dashboard.get('security_opt', []))
assert dashboard.get('cap_drop') == ['ALL'], dashboard.get('cap_drop')
assert dashboard['healthcheck']['test'][:2] == ['CMD', 'wget'], dashboard['healthcheck']
assert not any('docker.sock' in str(volume) for volume in dashboard.get('volumes', []))
assert any('host.docker.internal:172.18.0.1' in item or 'host.docker.internal=172.18.0.1' in item for item in dashboard.get('extra_hosts', []))

# Fresh installs render no Python containers unless the legacy mail gateway
# profile is explicitly enabled.
assert 'mail-gateway' not in business['services'], business['services'].keys()
legacy_service = legacy['services']['mail-gateway']
assert legacy_service['profiles'] == ['legacy-mail-gateway'], legacy_service
assert not legacy_service.get('ports'), legacy_service.get('ports')
assert 'nopeus-business-dashboard@sha256:' in legacy_service['image'], legacy_service['image']
assert legacy_service.get('volumes'), legacy_service
assert legacy_service.get('pids_limit') == 256, legacy_service.get('pids_limit')
assert any(opt == 'no-new-privileges:true' for opt in legacy_service.get('security_opt', []))
print('compose template assertions passed')
PY
else
  echo 'Docker Compose CLI not available; skipped template render assertions'
fi

echo 'unified installer tests passed'
