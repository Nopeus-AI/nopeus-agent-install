#!/usr/bin/env bash
# Nopeus unified managed installer
# Installs Agent Core and the Business dashboard as two Compose projects on one
# private network, plus the nopeus lifecycle command and a narrow host updater.
set -euo pipefail
umask 077

RELEASE_ID="${NOPEUS_RELEASE_ID:-2026.12.34-v2}"
[[ "$RELEASE_ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || { printf 'Invalid NOPEUS_RELEASE_ID.\n' >&2; exit 2; }
INSTALLER_VERSION="1.0.0"
AGENT_API="v1"
DEFAULT_RELEASE_MANIFEST_URL='https://raw.githubusercontent.com/Nopeus-AI/nopeus-agent-install/main/unified/release-manifest.json'
DEFAULT_ASSET_BASE='https://raw.githubusercontent.com/Nopeus-AI/nopeus-agent-install/main'

# Digest-pinned images. Tags are kept only as operator-visible release labels.
DASHBOARD_IMAGE='ghcr.io/nopeus-ai/nopeus-business-v2@sha256:90d17686e1b1b012082113cf5253551c310ba7aedde9594dbbd9db3ca9a651e1'
DASHBOARD_TAG='business-v2'
# Only pulled for the opt-in legacy-mail-gateway profile (or while an operator
# is still on the Python v1 dashboard). Never used by a fresh install.
DASHBOARD_LEGACY_IMAGE='ghcr.io/nopeus-ai/nopeus-business-dashboard@sha256:f51d11581e3dc2ea9d50115d998a8ad29535207d2314e08ea21bf991cdc4f59a'
CORE_IMAGE='ghcr.io/nopeus-ai/nopeus-agent-core@sha256:3de9a834aad7ced7017af51041b5892cab13bf6997d94e38a616efdb4e87e8f4'
CORE_TAG='e8f2c308c4c17fbd2b2940d84fe5e32a19fd1867'
SANDBOX_IMAGE='ghcr.io/nopeus-ai/nopeus-agent-sandbox@sha256:4e3cd7b66fb6b22e7560cbae958e1962e11f1b2fcbacf072dd4f847f1f8d574d'
BROWSER_IMAGE='ghcr.io/nopeus-ai/nopeus-agent-browser-pool@sha256:af5f7da414eca5aa9a4a0f09c23766d55713e5ee0adb217ea2527708a6706ef5'
GATEWAY_IMAGE='ghcr.io/nopeus-ai/nopeus-agent-channel-gateway@sha256:b57cca2381f32625867b9aa9b0517c7a456a72d5628aaf2a97b4e92ab9e3c060'
MEDIA_IMAGE='ghcr.io/nopeus-ai/nopeus-agent-media@sha256:9b18634f1ea70ac3ad680571a0ee982623742d571d7cd30385ed9e179b4e8cac'
APPS_RUNTIME_IMAGE='ghcr.io/nopeus-ai/nopeus-agent-apps-runtime@sha256:041233be9b4770633a45e801e6dd82bae54dfadad54ef316a839512035c9cfbd'
DESKTOP_IMAGE='ghcr.io/nopeus-ai/nopeus-agent-desktop@sha256:3ffc1ac1aafd512867f7c6a319f703ac69fb8429a375b395fd649ce2e5891dbd'
BACKUP_IMAGE='ghcr.io/nopeus-ai/nopeus-agent-backup@sha256:5a44edb6873192ede8d6aab790037497e119173e139ed328646b84314b1df78e'
POSTGRES_IMAGE='postgres:18-alpine@sha256:0115267ab5a509022df9319c77be365cef335adb71556c75f60f5360ee247e71'

usage() {
  cat <<'HELP'
Usage: sudo bash unified/install.sh [options]

Installs Agent Core and the Business dashboard on one Linux x86-64 Docker host.
Only the dashboard gets a host port. It binds to 127.0.0.1 by default and joins
both the Agent internal network (to reach Core) and an outbound-capable network
(for OAuth, Nightmail and model providers).

Options:
  --domain DOMAIN              set the dashboard public origin to https://DOMAIN
  --public-url URL             public dashboard origin used for OAuth callbacks
  --bind ADDRESS               host address for the dashboard port (default 127.0.0.1)
  --port PORT                  dashboard host port (default 8080)
  --install-root DIR           installation root (default /opt/nopeus)
  --bin-dir DIR                launcher directory (default /usr/local/bin when writable)
  --agent-project NAME         Agent Compose project (default nopeus-agent-v1)
  --business-project NAME      Business Compose project (default nopeus-business)
  --release-manifest-url URL   release manifest used by nopeus update --check
  --updater-port PORT          host updater port (default 18775)
  --no-updater                 do not install the host updater service
  --dry-run                    print the plan without changing the host
  --no-tui                     do not open the guided setup wizard
  --yes                        unattended: do not open the guided setup wizard
  --help, -h                   show this help

Environment overrides mirror the options: NOPEUS_DOMAIN, NOPEUS_PUBLIC_URL,
NOPEUS_BIND_ADDRESS, NOPEUS_DASHBOARD_PORT, NOPEUS_INSTALL_ROOT, NOPEUS_BIN_DIR,
NOPEUS_AGENT_PROJECT, NOPEUS_BUSINESS_PROJECT, NOPEUS_RELEASE_MANIFEST_URL,
NOPEUS_UPDATER_PORT, NOPEUS_NO_UPDATER, NOPEUS_NO_TUI, NOPEUS_ASSET_BASE_URL,
NOPEUS_SYSTEMD_DIR, NOPEUS_SKIP_SYSTEMD.

After installing, the guided setup asks for the dashboard domain, checks DNS
and starts a managed Caddy TLS proxy. Use --no-tui to skip it and place your
own authenticated TLS reverse proxy in front of the loopback dashboard.
HELP
}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
warn() { printf 'Warning: %s\n' "$*" >&2; }
note() { printf '%s\n' "$*"; }

remove_ufw_updater_rule() {
  local interface_name="$1" subnet="$2" address="$3" port="$4"
  [[ -n "$interface_name" && -n "$subnet" && -n "$address" && -n "$port" ]] || return 0
  command -v ufw >/dev/null 2>&1 || return 0
  ufw delete allow in on "$interface_name" from "$subnet" to "$address" port "$port" proto tcp >/dev/null 2>&1 || true
}

dry_run=false
domain="${NOPEUS_DOMAIN:-}"
public_url="${NOPEUS_PUBLIC_URL:-}"
bind_address="${NOPEUS_BIND_ADDRESS:-127.0.0.1}"
dashboard_port="${NOPEUS_DASHBOARD_PORT:-8080}"
install_root="${NOPEUS_INSTALL_ROOT:-/opt/nopeus}"
# A copy of this script kept inside an installation root should repair that
# installation by default. The default remains /opt/nopeus for a fresh
# checkout or a piped `curl | bash` run.
if [[ -z "${NOPEUS_INSTALL_ROOT:-}" && -n "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != /dev/fd/* && -f "${BASH_SOURCE[0]}" ]]; then
  source_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
  if [[ -f "$source_dir/installation.json" ]]; then install_root="$source_dir"; fi
fi
bin_dir="${NOPEUS_BIN_DIR:-}"
agent_project="${NOPEUS_AGENT_PROJECT:-nopeus-agent-v1}"
business_project="${NOPEUS_BUSINESS_PROJECT:-nopeus-business}"
release_manifest_url="${NOPEUS_RELEASE_MANIFEST_URL:-$DEFAULT_RELEASE_MANIFEST_URL}"
updater_port="${NOPEUS_UPDATER_PORT:-18775}"
asset_base="${NOPEUS_ASSET_BASE_URL:-$DEFAULT_ASSET_BASE}"
asset_base="${asset_base%/}"
updater_enabled=true
tui_enabled=true
[[ "${NOPEUS_NO_UPDATER:-0}" == 1 ]] && updater_enabled=false
[[ "${NOPEUS_NO_TUI:-0}" == 1 ]] && tui_enabled=false
systemd_dir="${NOPEUS_SYSTEMD_DIR:-/etc/systemd/system}"
[[ "$systemd_dir" == /* ]] || die 'The systemd unit directory must be absolute.'
[[ "$systemd_dir" != *[[:space:]]* ]] || die 'The systemd unit directory must not contain whitespace.'

declare -A explicit=()
while (($#)); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --dry-run) dry_run=true; shift ;;
    --no-tui) tui_enabled=false; shift ;;
    --yes|--non-interactive) tui_enabled=false; shift ;;
    --domain) [[ $# -ge 2 ]] || die '--domain requires a value'; domain="$2"; explicit[domain]=1; shift 2 ;;
    --domain=*) domain="${1#*=}"; explicit[domain]=1; shift ;;
    --public-url) [[ $# -ge 2 ]] || die '--public-url requires a value'; public_url="$2"; explicit[public_url]=1; shift 2 ;;
    --public-url=*) public_url="${1#*=}"; explicit[public_url]=1; shift ;;
    --bind) [[ $# -ge 2 ]] || die '--bind requires a value'; bind_address="$2"; explicit[bind]=1; shift 2 ;;
    --bind=*) bind_address="${1#*=}"; explicit[bind]=1; shift ;;
    --port) [[ $# -ge 2 ]] || die '--port requires a value'; dashboard_port="$2"; explicit[port]=1; shift 2 ;;
    --port=*) dashboard_port="${1#*=}"; explicit[port]=1; shift ;;
    --install-root) [[ $# -ge 2 ]] || die '--install-root requires a value'; install_root="$2"; explicit[root]=1; shift 2 ;;
    --install-root=*) install_root="${1#*=}"; explicit[root]=1; shift ;;
    --bin-dir) [[ $# -ge 2 ]] || die '--bin-dir requires a value'; bin_dir="$2"; explicit[bin]=1; shift 2 ;;
    --bin-dir=*) bin_dir="${1#*=}"; explicit[bin]=1; shift ;;
    --agent-project) [[ $# -ge 2 ]] || die '--agent-project requires a value'; agent_project="$2"; explicit[agent]=1; shift 2 ;;
    --agent-project=*) agent_project="${1#*=}"; explicit[agent]=1; shift ;;
    --business-project) [[ $# -ge 2 ]] || die '--business-project requires a value'; business_project="$2"; explicit[business]=1; shift 2 ;;
    --business-project=*) business_project="${1#*=}"; explicit[business]=1; shift ;;
    --release-manifest-url) [[ $# -ge 2 ]] || die '--release-manifest-url requires a value'; release_manifest_url="$2"; explicit[manifest]=1; shift 2 ;;
    --release-manifest-url=*) release_manifest_url="${1#*=}"; explicit[manifest]=1; shift ;;
    --updater-port) [[ $# -ge 2 ]] || die '--updater-port requires a value'; updater_port="$2"; explicit[updater_port]=1; shift 2 ;;
    --updater-port=*) updater_port="${1#*=}"; explicit[updater_port]=1; shift ;;
    --no-updater) updater_enabled=false; explicit[updater]=1; shift ;;
    *) die "Unknown option: $1. Use --help." ;;
  esac
done

for command in docker curl python3 sha256sum tar gzip sed awk grep od head mktemp realpath df find seq timeout; do
  command -v "$command" >/dev/null 2>&1 || die "Required command missing: $command"
done
[[ "$(uname -s)" == Linux ]] || die 'The unified installer currently supports Linux only.'
[[ "$(uname -m)" == x86_64 ]] || die 'The unified installer currently supports Linux x86-64 only.'
docker compose version >/dev/null 2>&1 || die 'Docker Compose v2 is required.'
docker info >/dev/null 2>&1 || die 'Cannot access Docker. Run with sudo or as a user allowed to use the Docker socket.'
[[ "$(docker info --format '{{.OSType}}' 2>/dev/null)" == linux ]] || die 'A Linux Docker engine is required.'
arch="$(docker info --format '{{.Architecture}}' 2>/dev/null || true)"
case "$arch" in x86_64|amd64|'') ;; *) die "Docker reports unsupported architecture: $arch" ;; esac

install_root="$(realpath -m -- "$install_root")"
[[ "$install_root" == /* && "$install_root" != / ]] || die 'Choose a specific absolute install root.'
[[ "$install_root" != *[[:space:]]* ]] || die 'The install root must not contain whitespace.'
case "$install_root" in
  /|/usr|/usr/local|/etc|/var|/var/lib|/opt|/root|/home) die "Refusing unsafe install root: $install_root" ;;
  /tmp/*|/var/tmp/*)
    [[ "$updater_enabled" == false ]] || die 'Choose a persistent install root outside /tmp; the host updater uses a private temporary directory.'
    ;;
esac
[[ "$install_root" =~ ^/[A-Za-z0-9._/-]+$ ]] || die 'Install root may only contain letters, digits, dot, dash, underscore and slash.'
[[ "$agent_project" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die 'Invalid Agent Compose project name.'
[[ "$business_project" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die 'Invalid Business Compose project name.'
[[ "$dashboard_port" =~ ^[0-9]+$ ]] && ((dashboard_port >= 1 && dashboard_port <= 65535)) || die 'Dashboard port must be between 1 and 65535.'
[[ "$updater_port" =~ ^[0-9]+$ ]] && ((updater_port >= 1 && updater_port <= 65535)) || die 'Updater port must be between 1 and 65535.'
[[ "$dashboard_port" != "$updater_port" ]] || die 'Dashboard and updater ports must differ.'
python3 - "$bind_address" <<'PY' || die 'Dashboard bind address must be an IPv4 address (loopback by default).'
import ipaddress, sys
try:
    address = ipaddress.ip_address(sys.argv[1])
except ValueError:
    raise SystemExit(1)
if address.version != 4:
    raise SystemExit(1)
PY
[[ "$bind_address" != *[[:space:]]* ]] || die 'Bind address must not contain whitespace.'
case "$bind_address" in
  127.*|::1) ;;
  *) warn "The dashboard will bind to $bind_address. Use an authenticated TLS proxy or a private network; never expose it directly to the internet." ;;
esac
if [[ -n "$domain" ]]; then
  [[ "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die 'Invalid dashboard domain.'
  [[ "$domain" != *..* ]] || die 'Invalid dashboard domain.'
fi
if [[ -z "$public_url" && -n "$domain" ]]; then public_url="https://$domain"; fi
if [[ -n "$public_url" ]]; then
  [[ "$public_url" != *[[:space:]]* ]] || die 'Public URL must not contain whitespace.'
  python3 - "$public_url" <<'PY' || die 'Public URL must be an http(s) origin without a path or query.'
import sys, urllib.parse
value = sys.argv[1].rstrip('/')
parsed = urllib.parse.urlsplit(value)
try:
    port = parsed.port
except ValueError:
    raise SystemExit(1)
if parsed.scheme not in ('http', 'https') or not parsed.hostname or parsed.path not in ('', '/') or parsed.query or parsed.fragment or (port is not None and not 1 <= port <= 65535):
    raise SystemExit(1)
PY
  public_url="${public_url%/}"
fi
[[ "$release_manifest_url" != *$'\n'* ]] || die 'Invalid release manifest URL.'
[[ "$asset_base" != *$'\n'* ]] || die 'Invalid asset base URL.'

if [[ "$EUID" -eq 0 ]]; then
  if [[ -z "$bin_dir" ]]; then bin_dir=/usr/local/bin; fi
else
  if [[ "$install_root" == /opt/nopeus && -z "${NOPEUS_INSTALL_ROOT:-}" ]]; then
    install_root="$HOME/.local/share/nopeus"
  fi
  if [[ -z "$bin_dir" ]]; then
    if [[ -w /usr/local/bin ]]; then bin_dir=/usr/local/bin; else bin_dir="$HOME/.local/bin"; fi
  fi
  warn 'Installing as a non-root user. The host updater service will not be installed.'
  updater_enabled=false
fi
install_root="$(realpath -m -- "$install_root")"
bin_dir="$(realpath -m -- "$bin_dir")"
[[ "$bin_dir" =~ ^/[A-Za-z0-9._/-]+$ ]] || die 'Launcher directory may only contain letters, digits, dot, dash, underscore and slash.'
[[ "$bin_dir" != *[[:space:]]* ]] || die 'Launcher directory must not contain whitespace.'

if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1 && [[ "${NOPEUS_SKIP_SYSTEMD:-0}" != 1 ]]; then
  :
else
  if [[ "$updater_enabled" == true ]]; then
    warn 'systemd is not available. The host updater service will not be installed.'
  fi
  updater_enabled=false
fi
if [[ "$updater_enabled" == true && "$EUID" -ne 0 ]]; then
  updater_enabled=false
fi

manifest="$install_root/installation.json"
existing_install=false
partial_install=false
if [[ -e "$manifest" || -L "$manifest" ]]; then
  [[ -f "$manifest" && ! -L "$manifest" ]] || die "Refusing invalid installation manifest: $manifest"
  existing_install=true
  python3 - "$manifest" <<'PY' || die 'The existing installation manifest is not valid Nopeus JSON.'
import json, sys
with open(sys.argv[1], encoding='utf-8') as f:
    data = json.load(f)
assert data.get('schema_version') == 1
assert data.get('installer_version')
PY
  manifest_get() {
    python3 - "$manifest" "$1" <<'PY'
import json, sys
value = json.load(open(sys.argv[1], encoding='utf-8'))
for part in sys.argv[2].split('.'):
    if not isinstance(value, dict) or part not in value:
        print('')
        raise SystemExit(0)
    value = value[part]
if isinstance(value, bool):
    print('true' if value else 'false')
elif value is None or isinstance(value, (dict, list)):
    print('')
else:
    print(value)
PY
  }
  recorded_root="$(manifest_get install_root)"
  [[ "$(realpath -m -- "$recorded_root")" == "$install_root" ]] || die "The manifest at $manifest belongs to another install root: $recorded_root"
  if [[ -z "${explicit[root]:-}" ]]; then install_root="$(realpath -m -- "$recorded_root")"; fi
  [[ -z "${explicit[agent]:-}" || "$(manifest_get agent_project)" == "$agent_project" ]] || die 'The existing installation uses a different Agent project.'
  [[ -z "${explicit[business]:-}" || "$(manifest_get business_project)" == "$business_project" ]] || die 'The existing installation uses a different Business project.'
  agent_project="$(manifest_get agent_project)"
  business_project="$(manifest_get business_project)"
  if [[ -z "${explicit[domain]:-}" ]]; then domain="$(manifest_get domain)"; fi
  if [[ -z "${explicit[public_url]:-}" ]]; then public_url="$(manifest_get dashboard.public_url)"; fi
  if [[ -z "${explicit[bind]:-}" ]]; then bind_address="$(manifest_get dashboard.bind_address)"; fi
  if [[ -z "${explicit[port]:-}" ]]; then dashboard_port="$(manifest_get dashboard.port)"; fi
  if [[ -z "${explicit[updater_port]:-}" ]]; then updater_port="$(manifest_get updater.port)"; fi
  if [[ -z "${explicit[manifest]:-}" ]]; then release_manifest_url="$(manifest_get release_manifest_url)"; fi
  if [[ -z "${explicit[bin]:-}" ]]; then bin_dir="$(manifest_get launcher_dir)"; fi
  if [[ -z "${explicit[updater]:-}" ]]; then
    [[ "$(manifest_get updater.enabled)" == true ]] || updater_enabled=false
  fi
  [[ -n "$bind_address" && -n "$dashboard_port" && -n "$updater_port" ]] || die 'The existing manifest is missing dashboard or updater settings.'
  bin_dir="${bin_dir:-$install_root/bin}"
else
  manifest_get() { printf '\n'; }
fi
if [[ "$updater_enabled" == true ]] && ! command -v ip >/dev/null 2>&1; then
  die 'The host updater needs the ip command to verify Docker bridge addresses. Install iproute2 or rerun with --no-updater.'
fi
if [[ "$updater_enabled" == true ]]; then
  case "$install_root" in
    /tmp/*|/var/tmp/*|/home/*|/root/*)
      die 'The host updater cannot read an install root under /tmp, /var/tmp, /home or /root. Use a persistent path such as /opt/nopeus or rerun with --no-updater.'
      ;;
  esac
fi

# Re-running the installer repairs the installation; it does not silently
# upgrade images. `nopeus update` owns upgrades (backup, compatibility, health).
release_effective="$RELEASE_ID"
dashboard_image_effective="$DASHBOARD_IMAGE"
dashboard_legacy_image_effective="$DASHBOARD_LEGACY_IMAGE"
core_image_effective="$CORE_IMAGE"
sandbox_image_effective="$SANDBOX_IMAGE"
browser_image_effective="$BROWSER_IMAGE"
gateway_image_effective="$GATEWAY_IMAGE"
media_image_effective="$MEDIA_IMAGE"
apps_runtime_image_effective="$APPS_RUNTIME_IMAGE"
desktop_image_effective="$DESKTOP_IMAGE"
backup_image_effective="$BACKUP_IMAGE"

env_value() {
  local file="$1" key="$2"
  [[ -f "$file" && ! -L "$file" ]] || return 0
  sed -n "s/^${key}=//p" "$file" | tail -n 1
}

validate_image_value() {
  local value="$1" label="$2"
  [[ "$value" =~ @sha256:[a-f0-9]{64}$ ]] || die "Recorded $label image is not digest-pinned: $value"
}

if [[ "$existing_install" == false && -d "$install_root" && -f "$install_root/.nopeus-managed" ]] && \
   grep -Fq '# Nopeus unified installation' "$install_root/.nopeus-managed"; then
  partial_install=true
fi

if [[ "$existing_install" == true || "$partial_install" == true ]]; then
  if [[ "$existing_install" == true ]]; then
    release_effective="$(manifest_get release)"
  fi
  dashboard_image_effective="$(env_value "$install_root/business/.env" NOPEUS_IMAGE_DASHBOARD)"
  dashboard_legacy_image_effective="$(env_value "$install_root/business/.env" NOPEUS_IMAGE_DASHBOARD_LEGACY)"
  core_image_effective="$(env_value "$install_root/agent/.env" NOPEUS_IMAGE_CORE)"
  sandbox_image_effective="$(env_value "$install_root/agent/.env" NOPEUS_IMAGE_SANDBOX)"
  browser_image_effective="$(env_value "$install_root/agent/.env" NOPEUS_IMAGE_BROWSER_POOL)"
  gateway_image_effective="$(env_value "$install_root/agent/.env" NOPEUS_IMAGE_CHANNEL_GATEWAY)"
  media_image_effective="$(env_value "$install_root/agent/.env" NOPEUS_IMAGE_MEDIA)"
  apps_runtime_image_effective="$(env_value "$install_root/agent/.env" NOPEUS_IMAGE_AGENT_APPS_RUNTIME)"
  desktop_image_effective="$(env_value "$install_root/agent/.env" NOPEUS_IMAGE_DESKTOP)"
  backup_image_effective="$(env_value "$install_root/agent/.env" NOPEUS_IMAGE_BACKUP)"
  if [[ "$existing_install" == true ]]; then
    dashboard_image_effective="${dashboard_image_effective:-$(manifest_get images.dashboard)}"
    dashboard_legacy_image_effective="${dashboard_legacy_image_effective:-$(manifest_get images.dashboard_legacy)}"
    core_image_effective="${core_image_effective:-$(manifest_get images.agent_core)}"
    sandbox_image_effective="${sandbox_image_effective:-$(manifest_get images.agent_sandbox)}"
    browser_image_effective="${browser_image_effective:-$(manifest_get images.agent_browser_pool)}"
    gateway_image_effective="${gateway_image_effective:-$(manifest_get images.agent_channel_gateway)}"
    media_image_effective="${media_image_effective:-$(manifest_get images.agent_media)}"
    apps_runtime_image_effective="${apps_runtime_image_effective:-$(manifest_get images.agent_apps_runtime)}"
    desktop_image_effective="${desktop_image_effective:-$(manifest_get images.agent_desktop)}"
    backup_image_effective="${backup_image_effective:-$(manifest_get images.agent_backup)}"
  fi
  dashboard_image_effective="${dashboard_image_effective:-$DASHBOARD_IMAGE}"
  dashboard_legacy_image_effective="${dashboard_legacy_image_effective:-$DASHBOARD_LEGACY_IMAGE}"
  core_image_effective="${core_image_effective:-$CORE_IMAGE}"
  sandbox_image_effective="${sandbox_image_effective:-$SANDBOX_IMAGE}"
  browser_image_effective="${browser_image_effective:-$BROWSER_IMAGE}"
  gateway_image_effective="${gateway_image_effective:-$GATEWAY_IMAGE}"
  media_image_effective="${media_image_effective:-$MEDIA_IMAGE}"
  apps_runtime_image_effective="${apps_runtime_image_effective:-$APPS_RUNTIME_IMAGE}"
  desktop_image_effective="${desktop_image_effective:-$DESKTOP_IMAGE}"
  backup_image_effective="${backup_image_effective:-$BACKUP_IMAGE}"
  release_effective="${release_effective:-$RELEASE_ID}"
  for pair in \
    "dashboard:$dashboard_image_effective" \
    "dashboard legacy:$dashboard_legacy_image_effective" \
    "Agent Core:$core_image_effective" \
    "sandbox:$sandbox_image_effective" \
    "browser:$browser_image_effective" \
    "gateway:$gateway_image_effective" \
    "media:$media_image_effective" \
    "apps-runtime:$apps_runtime_image_effective" \
    "desktop:$desktop_image_effective" \
    "backup:$backup_image_effective"; do
    validate_image_value "${pair#*:}" "${pair%%:*}"
  done
fi

if [[ -e "$install_root" && ! -d "$install_root" ]]; then die "Install root is not a directory: $install_root"; fi
if [[ -L "$install_root" ]]; then die "Refusing symlinked install root: $install_root"; fi
if [[ -d "$install_root" ]]; then
  if [[ "$existing_install" == false ]]; then
    if [[ -n "$(find "$install_root" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
      # A failed first install can leave managed files but no manifest. Recover
      # only when the directory carries the installer's marker or every managed
      # artifact carries its marker.
      if [[ -f "$install_root/.nopeus-managed" ]] && grep -Fq '# Nopeus unified installation' "$install_root/.nopeus-managed"; then
        partial_install=true
      elif [[ -f "$install_root/agent/compose.yaml" && -f "$install_root/business/compose.yaml" && \
            -f "$install_root/release-manifest.json" && -f "$install_root/nopeus" ]] && \
         head -n 1 "$install_root/agent/compose.yaml" | grep -Fq '# Nopeus unified managed compose: Agent v1' && \
         head -n 1 "$install_root/business/compose.yaml" | grep -Fq '# Nopeus unified managed compose: Business dashboard' && \
         head -n 4 "$install_root/nopeus" | grep -Fq '# Nopeus unified managed launcher' && \
         python3 - "$install_root/release-manifest.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding='utf-8'))
assert data.get('schema') == 'nopeus.release-manifest/v1'
PY
      then
        partial_install=true
      else
        die "Refusing to install into non-empty unrelated directory: $install_root"
      fi
    fi
  fi
fi
parent_dir="$(dirname -- "$install_root")"
if [[ ! -d "$parent_dir" ]]; then
  if [[ "$dry_run" == true ]]; then
    [[ -w "$(dirname -- "$parent_dir")" ]] || die "Parent directory does not exist and is not creatable: $parent_dir"
  else
    mkdir -p -- "$parent_dir" 2>/dev/null || die "Cannot create parent directory: $parent_dir"
  fi
fi

if [[ ! -d "$bin_dir" ]]; then
  if [[ "$dry_run" == true ]]; then
    [[ -w "$(dirname -- "$bin_dir")" ]] || die "Launcher directory parent is not writable: $(dirname -- "$bin_dir")"
  else
    mkdir -p -- "$bin_dir" 2>/dev/null || die "Cannot create launcher directory: $bin_dir"
  fi
fi
if [[ -d "$bin_dir" ]]; then
  [[ -w "$bin_dir" ]] || die "Launcher directory is not writable: $bin_dir"
fi
launcher="$bin_dir/nopeus"
agent_alias="$bin_dir/nopeus-agent"
alias_safe=true

launcher_is_managed() {
  local path="$1" allow_relative="${2:-false}"
  [[ -e "$path" || -L "$path" ]] || return 0
  if [[ -L "$path" ]]; then
    local target resolved
    target="$(readlink -- "$path" || true)"
    resolved="$(python3 - "$path" "$install_root" <<'PY'
import os, sys
path, root = sys.argv[1], sys.argv[2]
target = os.readlink(path)
if os.path.isabs(target):
    print(os.path.realpath(target))
else:
    print(os.path.realpath(os.path.join(os.path.dirname(path), target)))
print(os.path.realpath(os.path.join(root, 'nopeus')))
PY
)"
    local first second
    first="$(sed -n '1p' <<<"$resolved")"
    second="$(sed -n '2p' <<<"$resolved")"
    if [[ "$first" == "$second" ]]; then return 0; fi
    if [[ "$allow_relative" == true && "$target" == nopeus ]]; then return 0; fi
    return 1
  fi
  [[ -f "$path" ]] || return 1
  head -n 3 -- "$path" 2>/dev/null | grep -Fq '# Nopeus unified managed launcher'
}

if ! launcher_is_managed "$launcher" false; then
  die "Refusing to replace unrelated command: $launcher. Choose --bin-dir or remove the old Nopeus installation."
fi
if ! launcher_is_managed "$agent_alias" true; then
  warn "Leaving unrelated command in place: $agent_alias (the main nopeus command will still be installed)."
  alias_safe=false
fi

port_free() {
  python3 - "$1" "$2" <<'PY'
import socket, sys
host, port = sys.argv[1], int(sys.argv[2])
family = socket.AF_INET6 if ':' in host else socket.AF_INET
sock = socket.socket(family, socket.SOCK_STREAM)
try:
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((host, port))
except OSError:
    raise SystemExit(1)
finally:
    sock.close()
PY
}

next_free_port() {
  local host="$1" start="$2" limit="${3:-200}" port
  for ((port = start; port < start + limit && port <= 65535; port++)); do
    if port_free "$host" "$port"; then
      printf '%s\n' "$port"
      return 0
    fi
  done
  return 1
}

if [[ "$existing_install" == false && "$partial_install" == false ]]; then
  for project in "$agent_project" "$business_project"; do
    if [[ -n "$(docker ps -aq --filter "label=com.docker.compose.project=$project" 2>/dev/null || true)" ]]; then
      die "Docker project '$project' already exists and is not owned by this installation. Choose another project name or remove it first."
    fi
  done
  for volume in "${agent_project}_pg-data" "${agent_project}_core-data" "${business_project}_dashboard-data"; do
    if docker volume inspect "$volume" >/dev/null 2>&1; then
      die "Docker volume '$volume' already exists but no Nopeus installation manifest was found. Refusing to adopt it."
    fi
  done
  if docker network inspect "${agent_project}_internal" >/dev/null 2>&1; then
    die "Docker network '${agent_project}_internal' already exists outside this installation. Refusing to adopt it."
  fi
  if ! port_free "$bind_address" "$dashboard_port"; then
    old_dashboard_port="$dashboard_port"
    replacement="$(next_free_port "$bind_address" "$((dashboard_port + 1))" 200 || true)"
    [[ -n "$replacement" ]] || die "No free dashboard port found near $bind_address:$dashboard_port."
    dashboard_port="$replacement"
    warn "Dashboard port $bind_address:$old_dashboard_port is in use. Using $bind_address:$dashboard_port instead."
    if [[ -n "$public_url" && "$public_url" == *":$old_dashboard_port"* ]]; then
      public_url="${public_url//:$old_dashboard_port/:$dashboard_port}"
      warn "Updated the public URL to use port $dashboard_port."
    fi
  fi
  if [[ "$updater_enabled" == true ]] && ! port_free "127.0.0.1" "$updater_port"; then
    old_updater_port="$updater_port"
    replacement="$(next_free_port "127.0.0.1" "$((updater_port + 1))" 200 || true)"
    [[ -n "$replacement" ]] || die "No free updater port found near 127.0.0.1:$updater_port."
    updater_port="$replacement"
    warn "Updater port 127.0.0.1:$old_updater_port is in use. Using 127.0.0.1:$updater_port instead."
  fi
fi

space_dir="$parent_dir"
[[ -d "$space_dir" ]] || space_dir="$(dirname -- "$parent_dir")"
free_kb="$(df -Pk -- "$space_dir" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
if [[ "$free_kb" =~ ^[0-9]+$ ]] && ((free_kb < 10 * 1024 * 1024)); then
  warn "Less than 10 GiB free under $parent_dir. Images, browser profiles and backups need space."
fi
mem_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || true)"
if [[ "$mem_kb" =~ ^[0-9]+$ ]] && ((mem_kb < 4 * 1024 * 1024)); then
  warn 'Less than 4 GiB RAM. Browser and Agent services may be slow.'
fi

script_dir=""
if [[ -n "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != /dev/fd/* && -f "${BASH_SOURCE[0]}" ]]; then
  script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
fi

agent_network="${agent_project}_internal"
business_network="${business_project}_egress"
dashboard_volume="${business_project}_dashboard-data"
dashboard_url="http://${bind_address}:${dashboard_port}"
if [[ "$bind_address" == "0.0.0.0" || "$bind_address" == "::" ]]; then
  dashboard_url="http://127.0.0.1:${dashboard_port}"
fi

if [[ "$dry_run" == true ]]; then
  existing_label=fresh
  if [[ "$existing_install" == true ]]; then
    existing_label='reuse recorded secrets and data'
  elif [[ "$partial_install" == true ]]; then
    existing_label='repair a partial install'
  fi
  note 'Nopeus unified installer dry run: no changes will be made.'
  note "  install root:       $install_root"
  note "  secrets:            $install_root/secrets (mode 0600)"
  note "  Agent project:      $agent_project"
  note "  Business project:   $business_project"
  note "  Agent network:      $agent_network (private; Core and workers only)"
  note "  Dashboard network:  $business_network (outbound-capable)"
  note "  Dashboard URL:      $dashboard_url"
  note "  Public URL:         ${public_url:-not set}"
  note "  Dashboard image:    $dashboard_image_effective"
  note "  Agent Core image:   $core_image_effective"
  note "  Launcher:           $launcher"
  note "  Agent alias:        $([[ "$alias_safe" == true ]] && printf '%s' "$agent_alias" || printf '%s' 'skipped (unrelated file exists)')"
  note "  Host updater:       $([[ "$updater_enabled" == true ]] && printf '%s' "127.0.0.1 and Docker bridge gateway, port $updater_port" || printf '%s' 'disabled')"
  note "  Existing install:   $existing_label"
  note ''
  note 'No DNS or TLS proxy is installed. The dashboard stays on loopback unless --bind is changed.'
  exit 0
fi

note 'Creating the installation layout...'
mkdir -p -- "$install_root"
chmod 700 "$install_root"
printf '# Nopeus unified installation\n' >"$install_root/.nopeus-managed"
chmod 600 "$install_root/.nopeus-managed"
for directory in agent business secrets backups updater; do
  path="$install_root/$directory"
  if [[ -L "$path" ]]; then die "Refusing symlinked installation directory: $path"; fi
  mkdir -p -- "$path"
  chmod 700 "$path"
done

ensure_regular_target() {
  local path="$1"
  [[ ! -L "$path" ]] || die "Refusing symlinked managed file: $path"
  [[ ! -e "$path" || -f "$path" ]] || die "Refusing to replace non-file: $path"
}

fetch_asset() {
  local relative="$1" destination="$2" mode="$3" marker="$4"
  ensure_regular_target "$destination"
  local temporary
  temporary="$(mktemp "$install_root/.asset.XXXXXX")"
  local local_candidate=""
  if [[ -n "$script_dir" ]]; then
    case "$relative" in
      # The checkout has the templates at unified/compose.*.yaml. A reinstall
      # from the recorded install root has them at agent/compose.yaml and
      # business/compose.yaml instead. Accept either without fetching remote
      # bytes when a reviewed local copy is already present.
      compose.agent.yaml) local_candidate="$script_dir/$relative"; [[ -f "$local_candidate" ]] || local_candidate="$script_dir/agent/compose.yaml" ;;
      compose.business.yaml) local_candidate="$script_dir/$relative"; [[ -f "$local_candidate" ]] || local_candidate="$script_dir/business/compose.yaml" ;;
      *) local_candidate="$script_dir/$relative" ;;
    esac
    [[ -f "$local_candidate" ]] || local_candidate=""
  fi
  if [[ -n "$local_candidate" ]]; then
    cp -- "$local_candidate" "$temporary"
  else
    curl --fail --silent --show-error --location --retry 3 --connect-timeout 15 --max-time 180 \
      "$asset_base/unified/$relative" -o "$temporary" </dev/null \
      || { rm -f -- "$temporary"; die "Could not download $relative from $asset_base"; }
  fi
  head -n 4 -- "$temporary" | grep -Fq "$marker" \
    || { rm -f -- "$temporary"; die "Downloaded $relative is not the expected Nopeus file."; }
  chmod "$mode" "$temporary"
  mv -- "$temporary" "$destination"
}

fetch_asset compose.agent.yaml "$install_root/agent/compose.yaml" 600 '# Nopeus unified managed compose: Agent v1'
fetch_asset compose.business.yaml "$install_root/business/compose.yaml" 600 '# Nopeus unified managed compose: Business dashboard'
fetch_asset nopeus "$install_root/nopeus" 700 '# Nopeus unified managed launcher'
fetch_asset updater/nopeus-updater.py "$install_root/updater/nopeus-updater.py" 700 '# Nopeus unified host updater'
if [[ -n "$script_dir" && -f "$script_dir/install.sh" ]]; then
  ensure_regular_target "$install_root/install.sh"
  if ! [[ "$script_dir/install.sh" -ef "$install_root/install.sh" ]]; then
    cp -- "$script_dir/install.sh" "$install_root/install.sh.tmp"
    chmod 700 "$install_root/install.sh.tmp"
    mv -- "$install_root/install.sh.tmp" "$install_root/install.sh"
  fi
else
  ensure_regular_target "$install_root/install.sh"
  curl --fail --silent --show-error --location --retry 3 --connect-timeout 15 \
    "$asset_base/unified/install.sh" -o "$install_root/install.sh" </dev/null \
    && chmod 700 "$install_root/install.sh" || warn 'Could not save a local copy of the installer.'
fi

random_hex() { od -An -N "$1" -tx1 /dev/urandom | tr -d ' \n'; }
read_secret() {
  local path="$install_root/secrets/$1"
  [[ -f "$path" && ! -L "$path" ]] || return 1
  chmod 600 "$path"
  cat -- "$path"
}
write_secret() {
  local path="$install_root/secrets/$1" value="$2" temporary
  ensure_regular_target "$path"
  temporary="$(mktemp "$install_root/secrets/.secret.XXXXXX")"
  printf '%s\n' "$value" >"$temporary"
  chmod 600 "$temporary"
  mv -- "$temporary" "$path"
}

agent_token="$(read_secret agent-token || true)"
vault_secret="$(read_secret vault-secret || true)"
postgres_password="$(read_secret postgres-password || true)"
updater_token="$(read_secret updater-token || true)"
channel_token="$(read_secret channel-auth-token || true)"
setup_code="$(read_secret dashboard-setup-code || true)"
business_vault_secret="$(read_secret business-vault-secret || true)"
existing_business_vault_secret="$(env_value "$install_root/business/.env" BUSINESS_VAULT_SECRET)"
[[ -n "$existing_business_vault_secret" ]] && business_vault_secret="$existing_business_vault_secret"
postgres_user="$(env_value "$install_root/agent/.env" POSTGRES_USER)"
postgres_user="${postgres_user:-nopeus}"
[[ "$postgres_user" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die 'POSTGRES_USER contains unsupported characters.'
if [[ "$existing_install" == true ]]; then
  for secret in agent-token vault-secret postgres-password channel-auth-token; do
    [[ -s "$install_root/secrets/$secret" ]] \
      || die "Existing installation is missing secrets/$secret. Refusing to rotate service credentials; restore the secret or use a fresh install root."
  done
  if [[ "$updater_enabled" == true && ! -s "$install_root/secrets/updater-token" ]]; then
    die "Existing installation is missing secrets/updater-token. Restore it or rerun with --no-updater."
  fi
elif [[ "$partial_install" == true ]] && docker volume inspect "${agent_project}_pg-data" >/dev/null 2>&1; then
  for secret in agent-token vault-secret postgres-password channel-auth-token; do
    [[ -s "$install_root/secrets/$secret" ]] \
      || die "A partial installation has data volumes but is missing secrets/$secret. Refusing to rotate credentials."
  done
fi
[[ -n "$setup_code" ]] || { setup_code="$(random_hex 32)"; write_secret dashboard-setup-code "$setup_code"; }
[[ -n "$agent_token" ]] || { agent_token="$(random_hex 32)"; write_secret agent-token "$agent_token"; }
[[ -n "$vault_secret" ]] || { vault_secret="$(random_hex 32)"; write_secret vault-secret "$vault_secret"; }
[[ -n "$postgres_password" ]] || { postgres_password="$(random_hex 24)"; write_secret postgres-password "$postgres_password"; }
[[ -n "$updater_token" ]] || { updater_token="$(random_hex 32)"; write_secret updater-token "$updater_token"; }
[[ -n "$channel_token" ]] || { channel_token="$(random_hex 32)"; write_secret channel-auth-token "$channel_token"; }
[[ -n "$business_vault_secret" ]] || { business_vault_secret="$(random_hex 32)"; write_secret business-vault-secret "$business_vault_secret"; }
# Persist the v2 vault key in the secrets directory even when it came from an
# older business/.env, so backups and re-runs keep the same encryption key.
write_secret business-vault-secret "$business_vault_secret"
note 'Generated or reused installation secrets (mode 0600).'

merge_env() {
  local file="$1"
  shift
  ensure_regular_target "$file"
  local updates
  updates="$(mktemp "$install_root/.envupdates.XXXXXX")"
  chmod 600 "$updates"
  printf '%s\n' "$@" >"$updates"
  python3 - "$file" "$updates" <<'PY'
import os, sys, tempfile
path, updates_path = sys.argv[1], sys.argv[2]
updates = {}
for line in open(updates_path, encoding='utf-8'):
    line = line.rstrip('\n')
    if not line or '=' not in line:
        continue
    key, value = line.split('=', 1)
    if not key or any(c in value for c in ('\n', '\r', '\x00')):
        raise SystemExit(2)
    updates[key] = value
lines = []
if os.path.exists(path):
    with open(path, encoding='utf-8') as handle:
        lines = handle.read().splitlines()
seen = set()
output = []
for line in lines:
    key = ''
    stripped = line.strip()
    if stripped and not stripped.startswith('#') and '=' in stripped:
        key = stripped.split('=', 1)[0].strip()
        if key.startswith('export '):
            key = key[7:].strip()
    if key in updates:
        output.append(f'{key}={updates[key]}')
        seen.add(key)
    else:
        output.append(line)
for key, value in updates.items():
    if key not in seen:
        output.append(f'{key}={value}')
directory = os.path.dirname(path)
descriptor, temporary = tempfile.mkstemp(prefix='.env.', dir=directory)
try:
    os.fchmod(descriptor, 0o600)
    with os.fdopen(descriptor, 'w', encoding='utf-8') as handle:
        handle.write('\n'.join(output).rstrip('\n') + '\n')
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temporary, path)
except BaseException:
    try: os.unlink(temporary)
    except OSError: pass
    raise
PY
  rm -f -- "$updates"
  chmod 600 "$file"
}

cookie_secure=0
if [[ "$public_url" == https://* ]]; then cookie_secure=1; fi
updater_url=""
updater_token_value=""
if [[ "$updater_enabled" == true ]]; then
  updater_url="http://host.docker.internal:${updater_port}"
  updater_token_value="$updater_token"
fi

# Build the PostgreSQL URL without ever printing the password. Percent-encode
# it so operator-supplied passwords with URL delimiters still parse.
postgres_password_encoded="$(python3 - "$postgres_password" <<'PY'
import sys, urllib.parse
print(urllib.parse.quote(sys.argv[1], safe=''))
PY
)"
business_database_url="postgres://${postgres_user}:${postgres_password_encoded}@postgres:5432/nopeus_business"

merge_env "$install_root/agent/.env" \
  "NOPEUS_IMAGE_POSTGRES=$POSTGRES_IMAGE" \
  "NOPEUS_IMAGE_CORE=$core_image_effective" \
  "NOPEUS_IMAGE_SANDBOX=$sandbox_image_effective" \
  "NOPEUS_IMAGE_BROWSER_POOL=$browser_image_effective" \
  "NOPEUS_IMAGE_CHANNEL_GATEWAY=$gateway_image_effective" \
  "NOPEUS_IMAGE_MEDIA=$media_image_effective" \
  "NOPEUS_IMAGE_AGENT_APPS_RUNTIME=$apps_runtime_image_effective" \
  "NOPEUS_IMAGE_DESKTOP=$desktop_image_effective" \
  "NOPEUS_IMAGE_BACKUP=$backup_image_effective" \
  "NOPEUS_AGENT_TOKEN=$agent_token" \
  "NOPEUS_VAULT_SECRET=$vault_secret" \
  "POSTGRES_PASSWORD=$postgres_password" \
  "POSTGRES_DB=nopeus_agent" \
  "POSTGRES_USER=nopeus" \
  "CHANNEL_AUTH_TOKEN=$channel_token" \
  "CHANNEL_AUTH_URL=http://dashboard:8080/api/internal/channel-authorize" \
  "CHANNEL_PUBLIC_URL=$public_url"

merge_env "$install_root/business/.env" \
  "NOPEUS_IMAGE_DASHBOARD=$dashboard_image_effective" \
  "NOPEUS_IMAGE_DASHBOARD_LEGACY=$dashboard_legacy_image_effective" \
  "NOPEUS_AGENT_NETWORK=$agent_network" \
  "DATABASE_URL=$business_database_url" \
  "BUSINESS_VAULT_SECRET=$business_vault_secret" \
  "BUSINESS_TRUST_PROXY=1" \
  "BUSINESS_AGENT_URL=http://core:4000" \
  "BUSINESS_AGENT_TOKEN=$agent_token" \
  "BUSINESS_CHANNEL_AUTH_TOKEN=$channel_token" \
  "BUSINESS_PUBLIC_URL=$public_url" \
  "BUSINESS_COOKIE_SECURE=$cookie_secure" \
  "BUSINESS_BIND_ADDRESS=$bind_address" \
  "BUSINESS_BIND_PORT=$dashboard_port" \
  "BUSINESS_UPDATER_URL=$updater_url" \
  "BUSINESS_UPDATER_TOKEN=$updater_token_value" \
  "BUSINESS_MAIL_GATEWAY_URL=" \
  "NOPEUS_WA_RELAY_URL=${NOPEUS_WA_RELAY_URL:-https://telemetry.nopeus.xyz}" \
  "NOPEUS_UPDATER_HOST=host-gateway"

write_release_manifest() {
  local destination="$install_root/release-manifest.json"
  ensure_regular_target "$destination"
  REL_DASHBOARD="$dashboard_image_effective" \
  REL_DASHBOARD_LEGACY="$dashboard_legacy_image_effective" \
  REL_AGENT_CORE="$core_image_effective" \
  REL_AGENT_SANDBOX="$sandbox_image_effective" \
  REL_AGENT_BROWSER_POOL="$browser_image_effective" \
  REL_AGENT_CHANNEL_GATEWAY="$gateway_image_effective" \
  REL_AGENT_MEDIA="$media_image_effective" \
  REL_AGENT_APPS_RUNTIME="$apps_runtime_image_effective" \
  REL_AGENT_DESKTOP="$desktop_image_effective" \
  REL_AGENT_BACKUP="$backup_image_effective" \
  REL_MANIFEST_URL="$release_manifest_url" \
  REL_RELEASE="$release_effective" \
  REL_DASHBOARD_TAG="$DASHBOARD_TAG" \
  python3 - "$destination" <<'PY'
import datetime, json, os, sys, tempfile
destination = sys.argv[1]
keys = {
    'dashboard': 'REL_DASHBOARD',
    'dashboard_legacy': 'REL_DASHBOARD_LEGACY',
    'agent_core': 'REL_AGENT_CORE',
    'agent_sandbox': 'REL_AGENT_SANDBOX',
    'agent_browser_pool': 'REL_AGENT_BROWSER_POOL',
    'agent_channel_gateway': 'REL_AGENT_CHANNEL_GATEWAY',
    'agent_media': 'REL_AGENT_MEDIA',
    'agent_apps_runtime': 'REL_AGENT_APPS_RUNTIME',
    'agent_desktop': 'REL_AGENT_DESKTOP',
    'agent_backup': 'REL_AGENT_BACKUP',
}
data = {
    'schema': 'nopeus.release-manifest/v1',
    'schema_version': 1,
    'release': os.environ['REL_RELEASE'],
    'released_at': datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat().replace('+00:00', 'Z'),
    'channel': 'pilot',
    'notes': ['Installed by the Nopeus unified installer.'],
    'compatibility': {
        'min_installer': '1.0.0',
        'agent_api': 'v1',
        'notes': ['Downgrades need a matching database backup; image rollback is not a schema rollback.'],
    },
    'sequence': ['dashboard', 'agent'],
    'images': {name: os.environ[env] for name, env in keys.items()},
    'tags': {'dashboard': os.environ['REL_DASHBOARD_TAG'], 'agent_core': 'business-review-candidate'},
    'manifest_url': os.environ['REL_MANIFEST_URL'],
}
directory = os.path.dirname(destination)
descriptor, temporary = tempfile.mkstemp(prefix='.release.', dir=directory)
try:
    os.fchmod(descriptor, 0o600)
    with os.fdopen(descriptor, 'w', encoding='utf-8') as handle:
        json.dump(data, handle, indent=2, sort_keys=True)
        handle.write('\n')
    os.replace(temporary, destination)
except BaseException:
    try: os.unlink(temporary)
    except OSError: pass
    raise
PY
}
write_release_manifest

pull_images() {
  note 'Pulling digest-pinned images...'
  local agent_compose=(docker compose --env-file "$install_root/agent/.env" -p "$agent_project" -f "$install_root/agent/compose.yaml")
  local business_compose=(docker compose --env-file "$install_root/business/.env" -p "$business_project" -f "$install_root/business/compose.yaml")
  if [[ -f "$install_root/business/compose.proxy.yaml" ]] && \
     head -n 1 "$install_root/business/compose.proxy.yaml" | grep -Fq '# Nopeus managed existing-proxy override'; then
    business_compose+=(-f "$install_root/business/compose.proxy.yaml")
  fi
  if ! "${agent_compose[@]}" pull; then
    cat >&2 <<'PULL_ERROR'
Could not pull the pinned Agent images from GHCR.
Check outbound network access and free disk space. The packages are public; if a
registry requires authentication, run `docker login ghcr.io` once and retry.
PULL_ERROR
    exit 1
  fi
  if ! "${business_compose[@]}" pull; then
    die 'Could not pull the pinned Business dashboard image from GHCR. Check network access and disk space.'
  fi
}

pull_images

agent_compose=(docker compose --env-file "$install_root/agent/.env" -p "$agent_project" -f "$install_root/agent/compose.yaml")
business_compose=(docker compose --env-file "$install_root/business/.env" -p "$business_project" -f "$install_root/business/compose.yaml")
if [[ -f "$install_root/business/compose.proxy.yaml" ]] && \
   head -n 1 "$install_root/business/compose.proxy.yaml" | grep -Fq '# Nopeus managed existing-proxy override'; then
  business_compose+=(-f "$install_root/business/compose.proxy.yaml")
fi

note 'Starting Agent Core, PostgreSQL and capability services...'
"${agent_compose[@]}" up -d --wait --wait-timeout 900 --no-build \
  || die 'The Agent stack did not become healthy. Inspect: docker compose -p '"$agent_project"' logs'

psql_scalar() {
  local database="$1" query="$2"
  "${agent_compose[@]}" exec -T postgres psql -U "$postgres_user" -d "$database" -tAc "$query" </dev/null
}

ensure_business_database() {
  local exists
  exists="$(psql_scalar postgres "SELECT 1 FROM pg_database WHERE datname = 'nopeus_business'" | tr -d '[:space:]')" \
    || die 'Could not query PostgreSQL for the nopeus_business database.'
  if [[ "$exists" == "1" ]]; then
    note 'PostgreSQL database nopeus_business already exists.'
    return 0
  fi
  note 'Creating PostgreSQL database nopeus_business...'
  psql_scalar postgres "CREATE DATABASE nopeus_business OWNER \"$postgres_user\"" >/dev/null \
    || die 'Could not create the nopeus_business database.'
}

business_volume_has_sqlite() {
  [[ "$dashboard_image_effective" == *nopeus-business-v2* ]] || return 1
  docker volume inspect "$dashboard_volume" >/dev/null 2>&1 || return 1
  docker run --rm --network none --user 0:0 \
    -v "$dashboard_volume:/data:ro" \
    --entrypoint sh "$dashboard_image_effective" \
    -c 'test -s /data/business.sqlite3' >/dev/null 2>&1
}

business_sqlite_migration_needed() {
  local rows marker
  rows="$(psql_scalar nopeus_business "SELECT CASE WHEN to_regclass('public.bus_users') IS NULL THEN 0 ELSE (SELECT count(*) FROM bus_users) END" | tr -d '[:space:]')" \
    || die 'Could not inspect the Business v2 user table.'
  marker="$(psql_scalar nopeus_business "SELECT CASE WHEN to_regclass('public.bus_org_settings') IS NULL THEN 0 ELSE (SELECT count(*) FROM bus_org_settings WHERE key = 'migration.sqlite_audit_max_id') END" | tr -d '[:space:]')" \
    || die 'Could not inspect the Business v1 migration marker.'
  [[ "$rows" == "0" || "$marker" == "0" ]]
}

migrate_business_sqlite_if_needed() {
  if ! business_volume_has_sqlite; then
    return 0
  fi
  if ! business_sqlite_migration_needed; then
    note 'Business v1 data already migrated; skipping SQLite import.'
    return 0
  fi
  note 'Migrating Business v1 SQLite data into PostgreSQL (read-only source)...'
  docker run --rm --user 0 --network "$agent_network" \
    --security-opt no-new-privileges:true --cap-drop ALL \
    -v "$dashboard_volume:/data:ro" \
    -e "DATABASE_URL=$business_database_url" \
    -e "BUSINESS_VAULT_SECRET=$business_vault_secret" \
    "$dashboard_image_effective" \
    node dist/migrate-sqlite.js --sqlite /data/business.sqlite3 \
    || die 'Business v1 SQLite migration failed. The v1 dashboard volume was not modified; inspect the migration output and retry.'
}

ensure_business_database
migrate_business_sqlite_if_needed

volume_existed=false
if docker volume inspect "$dashboard_volume" >/dev/null 2>&1; then volume_existed=true; fi
note 'Creating the Business dashboard container and network...'
"${business_compose[@]}" create --no-build >/dev/null \
  || die 'Could not create the Business dashboard project. The Agent internal network may be missing.'
if ! docker network inspect "$business_network" >/dev/null 2>&1; then
  die "Business network '$business_network' was not created. Rerun with --help or inspect Compose output."
fi
bridge_gateway="$(docker network inspect "$business_network" --format '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null || true)"
updater_bind="127.0.0.1"
updater_firewall_tool="none"
updater_firewall_interface=""
updater_firewall_subnet=""
if [[ "$updater_enabled" == true ]]; then
  [[ "$bridge_gateway" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || die "Could not determine the Docker bridge gateway for '$business_network'. Ensure the Docker bridge network has IPv4 addressing, or rerun with --no-updater."
  updater_bind="127.0.0.1,$bridge_gateway"
  merge_env "$install_root/business/.env" "NOPEUS_UPDATER_HOST=$bridge_gateway"
  updater_firewall_subnet="$(docker network inspect "$business_network" --format '{{(index .IPAM.Config 0).Subnet}}' 2>/dev/null || true)"
  # Do not exit awk early: with `set -o pipefail`, ip can receive SIGPIPE
  # and make this assignment fail before the firewall rule is considered.
  updater_firewall_interface="$(ip -o addr show 2>/dev/null | awk -v gateway="$bridge_gateway" '$4 ~ "^" gateway "/" && !found {print $2; found=1}' || true)"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    if [[ -n "$updater_firewall_interface" && -n "$updater_firewall_subnet" ]]; then
      if ufw allow in on "$updater_firewall_interface" from "$updater_firewall_subnet" to "$bridge_gateway" port "$updater_port" proto tcp comment 'Nopeus host updater' >/dev/null 2>&1; then
        ufw reload >/dev/null 2>&1 || true
        updater_firewall_tool="ufw"
        note "Allowed the dashboard network to reach the host updater on ${bridge_gateway}:${updater_port}."
      else
        warn "Could not add the narrow UFW rule for the host updater. Allow ${updater_firewall_subnet} to reach ${bridge_gateway}:${updater_port}/tcp or updates will show as unavailable."
      fi
    else
      warn "Could not determine the Docker bridge interface or subnet for the host updater firewall rule."
    fi
  fi
fi

seed_setup_code() {
  local code="$1" volume="$2"
  printf '%s\n' "$code" | docker run --rm -i --network none --user 0:0 \
    -v "$volume:/var/lib/nopeus-business" \
    --entrypoint sh "$dashboard_image_effective" \
    -c 'umask 077; cat > /var/lib/nopeus-business/enrollment.key; chown 10001:10001 /var/lib/nopeus-business/enrollment.key; chmod 600 /var/lib/nopeus-business/enrollment.key; test -s /var/lib/nopeus-business/enrollment.key' \
    >/dev/null
}
read_setup_code_from_volume() {
  local volume="$1"
  docker run --rm --network none --user 0:0 \
    -v "$volume:/var/lib/nopeus-business" \
    --entrypoint cat "$dashboard_image_effective" /var/lib/nopeus-business/enrollment.key 2>/dev/null
}
setup_code_print=false
setup_code_available=false
if ! docker volume inspect "$dashboard_volume" >/dev/null 2>&1; then
  # Business v2 keeps no dashboard volume on a fresh install. The Python v1
  # one-time enrollment key only exists on installations upgraded from v1.
  note 'Business v2 uses PostgreSQL; no dashboard volume setup code is needed.'
elif [[ "$volume_existed" == false ]]; then
  seed_setup_code "$setup_code" "$dashboard_volume" || die 'Could not write the one-time dashboard setup code into the dashboard volume.'
  setup_code_print=true
  setup_code_available=true
else
  existing_code="$(read_setup_code_from_volume "$dashboard_volume" || true)"
  if [[ -z "$existing_code" ]]; then
    seed_setup_code "$setup_code" "$dashboard_volume" || die 'Could not initialize the dashboard setup code.'
    setup_code_print=true
  else
    existing_code="$(printf '%s' "$existing_code" | tr -d '\r\n')"
    write_secret dashboard-setup-code "$existing_code"
    setup_code="$existing_code"
    if [[ "$partial_install" == true ]]; then setup_code_print=true; fi
  fi
  setup_code_available=true
fi

write_manifest() {
  local unit_path="$1" updater_bind_value="$2"
  MANIFEST_ROOT="$install_root" \
  MANIFEST_RELEASE="$release_effective" \
  MANIFEST_INSTALLER_VERSION="$INSTALLER_VERSION" \
  MANIFEST_AGENT_API="$AGENT_API" \
  MANIFEST_AGENT_PROJECT="$agent_project" \
  MANIFEST_BUSINESS_PROJECT="$business_project" \
  MANIFEST_AGENT_COMPOSE="$install_root/agent/compose.yaml" \
  MANIFEST_AGENT_ENV="$install_root/agent/.env" \
  MANIFEST_BUSINESS_COMPOSE="$install_root/business/compose.yaml" \
  MANIFEST_BUSINESS_ENV="$install_root/business/.env" \
  MANIFEST_AGENT_NETWORK="$agent_network" \
  MANIFEST_BUSINESS_NETWORK="$business_network" \
  MANIFEST_DASHBOARD_URL="$dashboard_url" \
  MANIFEST_PUBLIC_URL="$public_url" \
  MANIFEST_BIND_ADDRESS="$bind_address" \
  MANIFEST_DASHBOARD_PORT="$dashboard_port" \
  MANIFEST_UPDATER_ENABLED="$updater_enabled" \
  MANIFEST_UPDATER_URL="$updater_url" \
  MANIFEST_UPDATER_BIND="$updater_bind_value" \
  MANIFEST_UPDATER_PORT="$updater_port" \
  MANIFEST_UPDATER_FIREWALL_TOOL="$updater_firewall_tool" \
  MANIFEST_UPDATER_FIREWALL_INTERFACE="$updater_firewall_interface" \
  MANIFEST_UPDATER_FIREWALL_SUBNET="$updater_firewall_subnet" \
  MANIFEST_UPDATER_FIREWALL_ADDRESS="$bridge_gateway" \
  MANIFEST_UPDATER_TOKEN_FILE="$install_root/secrets/updater-token" \
  MANIFEST_UPDATER_SCRIPT="$install_root/updater/nopeus-updater.py" \
  MANIFEST_UPDATER_UNIT="$unit_path" \
  MANIFEST_LAUNCHER="$launcher" \
  MANIFEST_AGENT_ALIAS="$([[ "$alias_safe" == true ]] && printf '%s' "$agent_alias" || true)" \
  MANIFEST_LAUNCHER_DIR="$bin_dir" \
  MANIFEST_SECRETS_DIR="$install_root/secrets" \
  MANIFEST_BACKUPS_DIR="$install_root/backups" \
  MANIFEST_RELEASE_MANIFEST_URL="$release_manifest_url" \
  MANIFEST_DASHBOARD_IMAGE="$dashboard_image_effective" \
  MANIFEST_DASHBOARD_LEGACY_IMAGE="$dashboard_legacy_image_effective" \
  MANIFEST_CORE_IMAGE="$core_image_effective" \
  MANIFEST_SANDBOX_IMAGE="$sandbox_image_effective" \
  MANIFEST_BROWSER_IMAGE="$browser_image_effective" \
  MANIFEST_GATEWAY_IMAGE="$gateway_image_effective" \
  MANIFEST_MEDIA_IMAGE="$media_image_effective" \
  MANIFEST_APPS_RUNTIME_IMAGE="$apps_runtime_image_effective" \
  MANIFEST_DESKTOP_IMAGE="$desktop_image_effective" \
  MANIFEST_BACKUP_IMAGE="$backup_image_effective" \
  MANIFEST_DASHBOARD_TAG="$DASHBOARD_TAG" \
  python3 - "$manifest" <<'PY'
import datetime, json, os, sys, tempfile
path = sys.argv[1]
def env(name):
    return os.environ.get(name, '')
def boolean(name):
    return env(name) == 'true'
def list_env(name):
    return [item for item in env(name).replace(';', ',').split(',') if item]
previous = {}
try:
    if os.path.isfile(path) and not os.path.islink(path):
        with open(path, encoding='utf-8') as handle:
            previous = json.load(handle)
except (OSError, ValueError):
    previous = {}
now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat().replace('+00:00', 'Z')
agent_project = env('MANIFEST_AGENT_PROJECT')
business_project = env('MANIFEST_BUSINESS_PROJECT')
data = {
    'schema_version': 1,
    'installer_version': env('MANIFEST_INSTALLER_VERSION'),
    'release': env('MANIFEST_RELEASE'),
    'agent_api': env('MANIFEST_AGENT_API'),
    'install_root': env('MANIFEST_ROOT'),
    'installed_at': previous.get('installed_at', now),
    'updated_at': now,
    'agent_project': agent_project,
    'business_project': business_project,
    'agent': {
        'project': agent_project,
        'compose': env('MANIFEST_AGENT_COMPOSE'),
        'env': env('MANIFEST_AGENT_ENV'),
    },
    'business': {
        'project': business_project,
        'compose': env('MANIFEST_BUSINESS_COMPOSE'),
        'env': env('MANIFEST_BUSINESS_ENV'),
    },
    'networks': {
        'agent_internal': env('MANIFEST_AGENT_NETWORK'),
        'business_egress': env('MANIFEST_BUSINESS_NETWORK'),
    },
    'dashboard': {
        'url': env('MANIFEST_DASHBOARD_URL'),
        'public_url': env('MANIFEST_PUBLIC_URL'),
        'bind_address': env('MANIFEST_BIND_ADDRESS'),
        'port': int(env('MANIFEST_DASHBOARD_PORT')),
    },
    'updater': {
        'enabled': boolean('MANIFEST_UPDATER_ENABLED'),
        'url': env('MANIFEST_UPDATER_URL'),
        'bind': list_env('MANIFEST_UPDATER_BIND'),
        'port': int(env('MANIFEST_UPDATER_PORT')),
        'firewall': {
            'tool': env('MANIFEST_UPDATER_FIREWALL_TOOL'),
            'interface': env('MANIFEST_UPDATER_FIREWALL_INTERFACE'),
            'subnet': env('MANIFEST_UPDATER_FIREWALL_SUBNET'),
            'address': env('MANIFEST_UPDATER_FIREWALL_ADDRESS'),
            'port': int(env('MANIFEST_UPDATER_PORT')),
        },
        'token_file': env('MANIFEST_UPDATER_TOKEN_FILE'),
        'script': env('MANIFEST_UPDATER_SCRIPT'),
        'service': 'nopeus-updater.service',
        'unit_path': env('MANIFEST_UPDATER_UNIT'),
    },
    'volumes': {
        'agent': [f'{agent_project}_pg-data', f'{agent_project}_channel-data', f'{agent_project}_core-data', f'{agent_project}_workspaces-data', f'{agent_project}_browser-profiles'],
        'business': [f'{business_project}_dashboard-data'],
    },
    'images': {
        'dashboard': env('MANIFEST_DASHBOARD_IMAGE'),
        'dashboard_legacy': env('MANIFEST_DASHBOARD_LEGACY_IMAGE'),
        'agent_core': env('MANIFEST_CORE_IMAGE'),
        'agent_sandbox': env('MANIFEST_SANDBOX_IMAGE'),
        'agent_browser_pool': env('MANIFEST_BROWSER_IMAGE'),
        'agent_channel_gateway': env('MANIFEST_GATEWAY_IMAGE'),
        'agent_media': env('MANIFEST_MEDIA_IMAGE'),
        'agent_apps_runtime': env('MANIFEST_APPS_RUNTIME_IMAGE'),
        'agent_desktop': env('MANIFEST_DESKTOP_IMAGE'),
        'agent_backup': env('MANIFEST_BACKUP_IMAGE'),
    },
    'tags': {
        'dashboard': env('MANIFEST_DASHBOARD_TAG'),
        'agent_core': 'business-review-candidate',
    },
    'launcher': env('MANIFEST_LAUNCHER'),
    'agent_alias': env('MANIFEST_AGENT_ALIAS'),
    'launcher_dir': env('MANIFEST_LAUNCHER_DIR'),
    'secrets_dir': env('MANIFEST_SECRETS_DIR'),
    'backups_dir': env('MANIFEST_BACKUPS_DIR'),
    'release_manifest_url': env('MANIFEST_RELEASE_MANIFEST_URL'),
    'last_backup': previous.get('last_backup'),
}
if previous.get('last_update'):
    data['last_update'] = previous['last_update']
if isinstance(previous.get('proxy'), dict):
    data['proxy'] = previous['proxy']
directory = os.path.dirname(path)
descriptor, temporary = tempfile.mkstemp(prefix='.installation.', dir=directory)
try:
    os.fchmod(descriptor, 0o600)
    with os.fdopen(descriptor, 'w', encoding='utf-8') as handle:
        json.dump(data, handle, indent=2, sort_keys=True)
        handle.write('\n')
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temporary, path)
except BaseException:
    try: os.unlink(temporary)
    except OSError: pass
    raise
PY
}

unit_path="$systemd_dir/nopeus-updater.service"
if [[ "$updater_enabled" == true ]]; then
  if [[ -e "$unit_path" && ! -f "$unit_path" ]]; then die "Refusing to replace non-file systemd unit: $unit_path"; fi
  if [[ -f "$unit_path" ]] && ! grep -Fq '# Nopeus unified host updater' "$unit_path"; then
    die "Refusing to replace unrelated systemd unit: $unit_path"
  fi
fi

write_manifest "$unit_path" "$updater_bind"

if [[ "$updater_enabled" == true ]]; then
  note 'Installing the narrow host updater...'
  ensure_regular_target "$install_root/updater/updater.env"
  cat >"$install_root/updater/updater.env" <<EOF
NOPEUS_INSTALL_ROOT=$install_root
NOPEUS_UPDATER_TOKEN_FILE=$install_root/secrets/updater-token
NOPEUS_UPDATER_BIND=$updater_bind
NOPEUS_UPDATER_PORT=$updater_port
NOPEUS_CLI=$install_root/nopeus
NOPEUS_UPDATER_AUDIT_LOG=$install_root/updater-audit.log
PYTHONUNBUFFERED=1
EOF
  chmod 600 "$install_root/updater/updater.env"
  python3_path="$(command -v python3)"
  [[ "$python3_path" != *[[:space:]]* ]] || die 'Python path must not contain whitespace.'
  mkdir -p -- "$install_root/updater/home" "$install_root/updater/docker" "$systemd_dir"
  chmod 700 "$install_root/updater/home" "$install_root/updater/docker"
  ensure_regular_target "$unit_path"
  cat >"$unit_path" <<EOF
[Unit]
Description=Nopeus host updater
# Nopeus unified host updater
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=$install_root
EnvironmentFile=$install_root/updater/updater.env
# Keep Docker's config and home inside the writable install root. ProtectHome
# would otherwise hide /root and break CLI plugin/config discovery.
Environment=HOME=$install_root/updater/home
Environment=DOCKER_CONFIG=$install_root/updater/docker
ExecStart=$python3_path $install_root/updater/nopeus-updater.py
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
ReadWritePaths=$install_root
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
RestrictSUIDSGID=true
LockPersonality=true
MemoryDenyWriteExecute=true
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$unit_path"
  systemctl daemon-reload || die 'systemctl daemon-reload failed.'
  systemctl enable nopeus-updater.service || die 'Could not enable the Nopeus host updater.'
  systemctl restart nopeus-updater.service || die 'Could not start the Nopeus host updater. Check: systemctl status nopeus-updater.service'
  ready=false
  for _ in $(seq 1 40); do
    if curl --silent --fail --max-time 2 -H "Authorization: Bearer $updater_token" \
      "http://127.0.0.1:${updater_port}/v1/status" >/dev/null 2>&1; then
      ready=true
      break
    fi
    sleep 0.5
  done
  if [[ "$ready" != true ]]; then
    systemctl --no-pager --full status nopeus-updater.service >&2 || true
    die 'The host updater did not become reachable on loopback. Inspect /var/log/syslog or journalctl -u nopeus-updater.'
  fi
  note "Host updater listening on 127.0.0.1:${updater_port} and Docker bridge ${bridge_gateway}:${updater_port}."
else
  if [[ "$(manifest_get updater.firewall.tool)" == ufw ]]; then
    remove_ufw_updater_rule \
      "$(manifest_get updater.firewall.interface)" \
      "$(manifest_get updater.firewall.subnet)" \
      "$(manifest_get updater.firewall.address)" \
      "$(manifest_get updater.firewall.port)"
  fi
  if [[ -f "$unit_path" ]] && grep -Fq '# Nopeus unified host updater' "$unit_path" 2>/dev/null; then
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
      systemctl disable --now nopeus-updater.service >/dev/null 2>&1 || true
      systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    rm -f -- "$unit_path"
  fi
  note 'Host updater disabled. The dashboard will show updates as unavailable.'
fi

note 'Starting the Business dashboard...'
"${business_compose[@]}" up -d --wait --wait-timeout 600 --no-build --force-recreate dashboard \
  || die 'The Business dashboard did not become healthy. Inspect: docker compose -p '"$business_project"' logs dashboard'

note 'Verifying dashboard-to-Core connectivity...'
connectivity_script="const u=process.env.BUSINESS_AGENT_URL.replace(/\/+$/,'')+'/v1/healthz';fetch(u,{headers:{Authorization:'Bearer '+process.env.BUSINESS_AGENT_TOKEN}}).then(r=>{if(!r.ok)throw new Error('HTTP '+r.status);return r.text()}).then(()=>console.log('ok')).catch(e=>{console.error(e.message);process.exit(1)})"
# Detach stdin: under `curl | bash` the script itself is on stdin, and a
# Docker exec that consumes stdin would silently end the installer here.
if ! timeout 30 "${business_compose[@]}" exec -T dashboard node -e "$connectivity_script" </dev/null >/dev/null; then
  die 'The dashboard is healthy but cannot reach Agent Core with the service token. Check the external Agent network attachment.'
fi
if [[ "$updater_enabled" == true ]]; then
  updater_check_script="const u=process.env.BUSINESS_UPDATER_URL.replace(/\/+$/,'')+'/v1/status';fetch(u,{headers:{Authorization:'Bearer '+process.env.BUSINESS_UPDATER_TOKEN}}).then(r=>{if(!r.ok)throw new Error('HTTP '+r.status);return r.text()}).then(()=>console.log('ok')).catch(e=>{console.error(e.message);process.exit(1)})"
  if ! timeout 20 "${business_compose[@]}" exec -T dashboard node -e "$updater_check_script" </dev/null >/dev/null; then
    warn 'The dashboard could not reach the host updater. Updates will show as unavailable. Check the bridge gateway and firewall.'
  else
    note 'Dashboard can reach the host updater.'
  fi
fi

note 'Installing the nopeus launcher...'
if ! [[ "$install_root/nopeus" -ef "$launcher" ]]; then
  ln -sfn "$install_root/nopeus" "$launcher"
fi
if [[ "$alias_safe" == true ]]; then
  ln -sfn nopeus "$agent_alias"
fi

printf '\nNopeus is running.\n'
printf '  Dashboard:  %s\n' "$dashboard_url"
if [[ "$setup_code_print" == true ]]; then
  printf '  Setup code: %s\n' "$setup_code"
elif [[ "$setup_code_available" == true ]]; then
  printf '  Setup code: already generated in %s (may have been consumed)\n' "$install_root/secrets/dashboard-setup-code"
else
  printf '  Setup code: not used by Business v2 (PostgreSQL identities)\n'
fi
if [[ -n "$public_url" ]]; then
  printf '  Public URL: %s\n' "$public_url"
  if [[ "$public_url" != https://* ]]; then
    warn 'Public URL is not HTTPS. Secure cookies are disabled for this installation.'
  fi
elif [[ "$tui_enabled" == true ]]; then
  printf '  Public URL: set in the guided setup\n'
else
  printf '  Public URL: not set; run `nopeus setup` or use --public-url behind a TLS proxy.\n'
fi
printf '  Install:    %s\n' "$install_root"
printf '  Updater:    %s\n' "$([[ "$updater_enabled" == true ]] && printf 'enabled on loopback and the Docker bridge' || printf 'disabled')"
printf '\nCommands:\n'
printf '  nopeus status\n'
printf '  nopeus update --check\n'
printf '  nopeus update\n'
printf '  nopeus backup [path]\n'
printf '  nopeus uninstall [--purge]\n'
printf '\nOnly the dashboard has a host port, and it is bound to %s by default.\n' "$bind_address"
printf 'Agent Core, PostgreSQL, sandbox, browser, channel gateway, media and apps-runtime have no host ports.\n'
if [[ ":$PATH:" != *":$bin_dir:"* ]]; then
  printf '\nAdd the launcher to PATH in this shell:\n  export PATH="%s:$PATH"\n' "$bin_dir"
fi
if [[ "$tui_enabled" == true ]] && { : </dev/tty; } 2>/dev/null; then
  if [[ "$existing_install" == true ]]; then
    printf '\nExisting installation detected. Starting the guided setup where it left off...\n'
  else
    printf '\nStarting the guided setup...\n'
  fi
  "$install_root/nopeus" setup </dev/tty || true
elif [[ "$tui_enabled" == true ]]; then
  printf '\nRun the guided setup in a terminal: sudo %s setup\n' "$launcher"
fi
