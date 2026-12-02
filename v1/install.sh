#!/usr/bin/env bash
# Nopeus Agent v1 public installer. No source checkout, build, or GitHub login.
set -euo pipefail
umask 077

REPOSITORY='Nopeus-AI/nopeus-agent-install'
REF='main'
COMPOSE_URL="https://raw.githubusercontent.com/${REPOSITORY}/${REF}/v1/compose.yaml"
INSTALLER_URL="https://raw.githubusercontent.com/${REPOSITORY}/${REF}/v1/install.sh"

force=false
case "${1:-}" in
  --force) force=true ;;
  --help|-h)
    cat <<'HELP'
Usage: curl -fsSL https://raw.githubusercontent.com/Nopeus-AI/nopeus-agent-install/main/v1/install.sh | bash

Installs the Nopeus v1 stack (core, sandbox, browser pool, channel gateway,
PostgreSQL) with published container images. Afterwards:

  nopeus              open the interactive Nopeus workspace
  nopeus login        connect a ChatGPT Plus/Pro subscription (no API key)
  nopeus status       show server health

Options:
  --force   replace a launcher left by the legacy 0.2.x install
  --help    show this help

Environment overrides:
  NOPEUS_PORT=4000                 core HTTP/SSE port
  NOPEUS_CHANNEL_PORT=4003         channel gateway port
  NOPEUS_IMAGE_TAG=latest          published image tag
  NOPEUS_V1_INSTALL_DIR=...        install directory
  NOPEUS_V1_PROJECT_NAME=...       Compose project name
  NOPEUS_BIN_DIR=...               launcher directory
HELP
    exit 0 ;;
  '') ;;
  *) printf 'Unknown option. Use --help.\n' >&2; exit 1 ;;
esac

die() { printf '%s\n' "$*" >&2; exit 1; }
command -v docker >/dev/null || die 'Docker is required. Install Docker Engine or run this on a Coolify server.'
docker compose version >/dev/null 2>&1 || die 'Docker Compose v2 is required.'
docker info >/dev/null 2>&1 || die 'Cannot access Docker. Use an account authorized to run Docker.'
command -v curl >/dev/null || die 'curl is required.'
[[ "$(uname -s)" == Linux ]] || die 'The v1 installer currently supports Linux servers.'
[[ "$(uname -m)" == x86_64 || "$(uname -m)" == aarch64 ]] || die 'The v1 installer supports x86-64 and arm64 Linux.'

install_dir="${NOPEUS_V1_INSTALL_DIR:-$HOME/.local/share/nopeus-agent-v1}"
project="${NOPEUS_V1_PROJECT_NAME:-nopeus-agent-v1}"
image_tag="${NOPEUS_IMAGE_TAG:-latest}"
core_port="${NOPEUS_PORT:-4000}"
channel_port="${NOPEUS_CHANNEL_PORT:-4003}"
[[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die 'Invalid Compose project name.'
[[ "$core_port" =~ ^[0-9]+$ && "$channel_port" =~ ^[0-9]+$ ]] || die 'Ports must be numeric.'

if [[ -n "${NOPEUS_BIN_DIR:-}" ]]; then bin_dir="$NOPEUS_BIN_DIR";
elif [[ -w /usr/local/bin ]]; then bin_dir=/usr/local/bin;
else bin_dir="$HOME/.local/bin"; fi
mkdir -p -- "$install_dir" "$bin_dir"

launcher="$bin_dir/nopeus"
alias_launcher="$bin_dir/nopeus-agent"
legacy=false
check_managed_launcher() {
  local target="$1" allow_self_link="${2:-false}"
  [[ -e "$target" || -L "$target" ]] || return 0
  if [[ -L "$target" ]]; then
    local link_dest
    link_dest="$(readlink -- "$target" || true)"
    if [[ "$allow_self_link" == true && ( "$link_dest" == nopeus || "$link_dest" == "$launcher" ) ]]; then
      return 0
    fi
    die "Refusing to replace non-file command: $target"
  fi
  [[ -f "$target" ]] || die "Refusing to replace non-file command: $target"
  local header
  header="$(head -n 3 -- "$target" || true)"
  if grep -Fq '# Nopeus v1 managed launcher' <<<"$header" || grep -Fq '# Nopeus Agent v1 managed launcher' <<<"$header"; then
    return 0
  elif grep -Fq '# Nopeus Agent managed launcher' <<<"$header"; then
    legacy=true
    if [[ "$force" != true ]]; then
      die "The legacy Nopeus Agent 0.2.x launcher already exists at $target.
Remove it with 'nopeus uninstall', install v1 with '--force', or choose NOPEUS_BIN_DIR."
    fi
  else
    die "Refusing to replace unrelated command: $target"
  fi
}
check_managed_launcher "$launcher" false
check_managed_launcher "$alias_launcher" true

random_hex() { od -An -N "$1" -tx1 /dev/urandom | tr -d ' \n'; }

env_file="$install_dir/.env"
if [[ ! -f "$env_file" ]]; then
  cat >"$env_file" <<EOF
NOPEUS_AGENT_TOKEN=$(random_hex 32)
NOPEUS_VAULT_SECRET=$(random_hex 32)
POSTGRES_PASSWORD=$(random_hex 24)
NOPEUS_IMAGE_TAG=$image_tag
NOPEUS_PORT=$core_port
NOPEUS_CHANNEL_PORT=$channel_port
EOF
  printf 'Generated fresh service secrets in %s\n' "$env_file"
else
  chmod 600 "$env_file"
  printf 'Reusing existing settings in %s\n' "$env_file"
fi

compose_file="$install_dir/compose.yaml"
tmp_compose="$(mktemp)"
script_dir=""
if [[ -n "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != /dev/fd/* ]]; then
  script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
fi
if [[ -n "${NOPEUS_V1_COMPOSE_FILE:-}" ]]; then
  cp -- "$NOPEUS_V1_COMPOSE_FILE" "$tmp_compose"
elif [[ -n "$script_dir" && -f "$script_dir/compose.yaml" ]]; then
  cp -- "$script_dir/compose.yaml" "$tmp_compose"
else
  printf 'Downloading the v1 Compose definition...\n'
  curl --fail --silent --show-error --location --retry 3 --connect-timeout 15 "$COMPOSE_URL" -o "$tmp_compose" </dev/null \
    || die 'Could not download the Compose definition.'
fi
head -n 1 "$tmp_compose" | grep -Fq '# Nopeus Agent v1 managed compose' \
  || die 'Downloaded Compose definition is not the expected Nopeus Agent v1 file.'
mv -- "$tmp_compose" "$compose_file"

# Keep the installer next to the stack so `nopeus-agent update` works offline.
if [[ -n "$script_dir" && -f "$script_dir/install.sh" ]]; then
  if ! [[ "$script_dir/install.sh" -ef "$install_dir/install.sh" ]]; then
    cp -- "$script_dir/install.sh" "$install_dir/install.sh"
  fi
else
  curl --fail --silent --show-error --location --retry 3 "$INSTALLER_URL" -o "$install_dir/install.sh" </dev/null || true
fi
chmod 700 "$install_dir/install.sh" 2>/dev/null || true

compose=(docker compose --env-file "$env_file" -p "$project" -f "$compose_file")

printf 'Pulling Nopeus Agent v1 images...\n'
if ! "${compose[@]}" pull; then
  cat >&2 <<'PULL_ERROR'
Could not pull the Nopeus Agent v1 images from GHCR.

The packages are private right now. Do one of these once, then rerun the installer:

  1. Make these GHCR packages public in GitHub:
     GitHub -> your profile/org -> Packages -> (package) -> Settings -> Change visibility
       nopeus-agent-core
       nopeus-agent-sandbox
       nopeus-agent-browser-pool
       nopeus-agent-channel-gateway
       nopeus-agent-media

  2. Or authenticate Docker with a GitHub token that can read packages:
       echo "$GHCR_TOKEN" | docker login ghcr.io -u YOUR_GITHUB_USER --password-stdin
PULL_ERROR
  exit 1
fi

printf 'Starting Nopeus Agent v1...\n'
"${compose[@]}" up -d --wait --wait-timeout 300 --no-build

launcher_tmp="$(mktemp "$bin_dir/.nopeus.XXXXXX")"
trap 'rm -f -- "${launcher_tmp:-}"' EXIT
{
  printf '#!/usr/bin/env bash\n# Nopeus v1 managed launcher\nset -euo pipefail\n'
  printf 'install_dir=%q\n' "$install_dir"
  printf 'project=%q\n' "$project"
  cat <<'LAUNCHER'
compose=(docker compose --env-file "$install_dir/.env" -p "$project" -f "$install_dir/compose.yaml")
cli=(node packages/cli/bin/nopeus-agent.js)
run_core() {
  if [[ -t 0 && -t 1 ]]; then
    exec "${compose[@]}" exec -e "TERM=${TERM:-xterm-256color}" -e "COLORTERM=${COLORTERM:-truecolor}" core "${cli[@]}" "$@"
  else
    exec "${compose[@]}" exec -T core "${cli[@]}" "$@"
  fi
}
case "${1:-}" in
  ""|-*)
    run_core "$@" ;;
  login|logout|chat|tui|run|status|workspaces|inbox|sessions|schedules|triggers|mcp|connectors|credentials|channels|memory|skills|checkpoints|help)
    run_core "$@" ;;
  backup|restore)
    image="$("${compose[@]}" --profile maintenance config --images backup-worker)"
    if ! docker image inspect "$image" >/dev/null 2>&1; then
      docker pull "$image"
    fi
    helper="$(mktemp)"
    trap 'rm -f -- "$helper"' EXIT
    docker run --rm --network none --entrypoint cat "$image" /opt/nopeus-v1-backup.sh >"$helper"
    NOPEUS_V1_BACKUP_IMAGE="$image" bash "$helper" "$@" --compose "$install_dir/compose.yaml" --env-file "$install_dir/.env" --project "$project"
    ;;
  start) exec "${compose[@]}" up -d --wait --wait-timeout 300 --no-build ;;
  stop) exec "${compose[@]}" stop ;;
  restart) exec "${compose[@]}" restart core ;;
  logs) exec "${compose[@]}" logs -f core ;;
  update) exec bash "$install_dir/install.sh" ;;
  uninstall)
    shift || true
    if [[ "${1:-}" == "--purge" ]]; then
      exec "${compose[@]}" down --volumes
    fi
    exec "${compose[@]}" down ;;
  *)
    printf 'Usage: nopeus [command] [options]\nCommands: (none -> open TUI), login, logout, chat, tui, run, status, workspaces, inbox, sessions, schedules, triggers, mcp, connectors, credentials, channels, memory, skills, checkpoints, backup, restore, start, stop, restart, logs, update, uninstall [--purge]\n' >&2
    exit 1 ;;
esac
LAUNCHER
} >"$launcher_tmp"
chmod 700 "$launcher_tmp"
mv -- "$launcher_tmp" "$launcher"
ln -sfn nopeus "$alias_launcher"
trap - EXIT

[[ "$legacy" == true ]] && printf 'Replaced the legacy 0.2.x launcher; its old stack was not touched.\n'
printf '\nNopeus is running.\n'
printf '  API:   http://127.0.0.1:%s\n' "${NOPEUS_PORT:-4000}"
printf '  Token: stored in %s (keep it secret)\n' "$env_file"
printf '\nNext:\n'
printf '  nopeus           open the interactive workspace\n'
printf '  nopeus login     connect ChatGPT Plus/Pro (no API key)\n'
printf '  nopeus status    check health and configured providers\n'
if [[ ":$PATH:" != *":$bin_dir:"* ]]; then
  printf '\nAdd the launcher to PATH in this shell:\n  export PATH="%s:$PATH"\n' "$bin_dir"
fi
