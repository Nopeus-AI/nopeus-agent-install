#!/usr/bin/env bash
# Shared fixture helper for unified installer lifecycle tests. It writes only
# into the caller-provided temporary install root and never needs Docker.
set -euo pipefail

write_unified_fixture() {
  local root="$1" bin="$2" unit="${3:-$1/systemd/nopeus-updater.service}"
  local repo
  repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
  mkdir -p "$root/agent" "$root/business" "$root/secrets" "$root/backups" \
    "$root/updater" "$bin" "$(dirname -- "$unit")"
  : >"$root/agent/compose.yaml"
  : >"$root/agent/.env"
  : >"$root/business/compose.yaml"
  : >"$root/business/.env"
  printf 'test-agent-token\n' >"$root/secrets/agent-token"
  printf 'test-vault-secret\n' >"$root/secrets/vault-secret"
  printf 'test-postgres-password\n' >"$root/secrets/postgres-password"
  printf 'test-setup-code\n' >"$root/secrets/dashboard-setup-code"
  printf 'test-updater-token\n' >"$root/secrets/updater-token"
  printf 'test-channel-token\n' >"$root/secrets/channel-auth-token"
  chmod 600 "$root/secrets/"*
  cp "$repo/unified/nopeus" "$root/nopeus"
  chmod 700 "$root/nopeus"
  ln -sfn "$root/nopeus" "$bin/nopeus"
  ln -sfn nopeus "$bin/nopeus-agent"
  cat >"$unit" <<EOF
[Unit]
Description=Nopeus host updater
# Nopeus unified host updater
[Service]
ExecStart=/usr/bin/python3 $root/updater/nopeus-updater.py
EOF
  python3 - "$root" "$bin" "$unit" "$repo/unified/release-manifest.example.json" <<'PY'
import json, os, sys
root, bin_dir, unit, example = sys.argv[1:]
example = json.load(open(example, encoding='utf-8'))
agent_project = 'nopeus-unified-test-agent'
business_project = 'nopeus-unified-test-business'
data = {
    'schema_version': 1,
    'installer_version': '1.0.0',
    'release': '2026.12.30-pilot',
    'agent_api': 'v1',
    'install_root': root,
    'agent_project': agent_project,
    'business_project': business_project,
    'agent': {
        'project': agent_project,
        'compose': os.path.join(root, 'agent/compose.yaml'),
        'env': os.path.join(root, 'agent/.env'),
    },
    'business': {
        'project': business_project,
        'compose': os.path.join(root, 'business/compose.yaml'),
        'env': os.path.join(root, 'business/.env'),
    },
    'networks': {
        'agent_internal': agent_project + '_internal',
        'business_egress': business_project + '_egress',
    },
    'dashboard': {
        'url': 'http://127.0.0.1:8080',
        'public_url': '',
        'bind_address': '127.0.0.1',
        'port': 8080,
    },
    'updater': {
        'enabled': True,
        'url': 'http://host.docker.internal:18775',
        'bind': ['127.0.0.1'],
        'port': 18775,
        'token_file': os.path.join(root, 'secrets/updater-token'),
        'script': os.path.join(root, 'updater/nopeus-updater.py'),
        'service': 'nopeus-updater.service',
        'unit_path': unit,
    },
    'volumes': {
        'agent': [
            agent_project + '_pg-data',
            agent_project + '_channel-data',
            agent_project + '_core-data',
            agent_project + '_workspaces-data',
            agent_project + '_browser-profiles',
        ],
        'business': [business_project + '_dashboard-data'],
    },
    'images': example['images'],
    'tags': example.get('tags', {}),
    'launcher': os.path.join(bin_dir, 'nopeus'),
    'agent_alias': os.path.join(bin_dir, 'nopeus-agent'),
    'launcher_dir': bin_dir,
    'secrets_dir': os.path.join(root, 'secrets'),
    'backups_dir': os.path.join(root, 'backups'),
    'release_manifest_url': example.get('manifest_url', ''),
}
with open(os.path.join(root, 'installation.json'), 'w', encoding='utf-8') as handle:
    json.dump(data, handle, indent=2)
PY
  chmod 600 "$root/installation.json"
}

free_port() {
  python3 - <<'PY'
import socket
s = socket.socket()
s.bind(('127.0.0.1', 0))
print(s.getsockname()[1])
s.close()
PY
}
