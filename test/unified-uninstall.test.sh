#!/usr/bin/env bash
set -euo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=unified-fixture.sh
source "$repo/test/unified-fixture.sh"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/bin"
cat >"$work/bin/docker" <<'EOF'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$FAKE_DOCKER_LOG"
case "$*" in
  "compose "*" down "*) exit 0 ;;
  ps\ -a\ --filter\ label=com.docker.compose.project=*) printf 'container-%s\n' "${3##*=}" ;;
  network\ ls\ --filter\ label=com.docker.compose.project=*)
    case "$*" in
      *nopeus-unified-test-agent*) printf 'nopeus-unified-test-agent_internal\n' ;;
      *nopeus-unified-test-business*) printf 'nopeus-unified-test-business_egress\n' ;;
    esac ;;
  volume\ ls\ -q\ --filter\ label=com.docker.compose.project=*)
    case "$*" in
      *nopeus-unified-test-agent*)
        printf 'nopeus-unified-test-agent_pg-data\nnopeus-unified-test-agent_core-data\nnopeus-unified-test-agent_channel-data\nnopeus-unified-test-agent_workspaces-data\nnopeus-unified-test-agent_browser-profiles\nunrelated-volume\n' ;;
      *nopeus-unified-test-business*) printf 'nopeus-unified-test-business_dashboard-data\n' ;;
    esac ;;
  volume\ inspect\ *)
    [[ "${FAKE_VOLUMES_ABSENT:-0}" == 1 ]] && exit 1
    exit 0 ;;
  volume\ rm\ *) exit 0 ;;
  image\ rm\ *) exit 0 ;;
  rm\ -f\ *) exit 0 ;;
  network\ rm\ *) exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH"
export FAKE_DOCKER_LOG="$work/docker.log"

cli="$repo/unified/nopeus"

# --- dry run: exact plan, no mutating Docker calls --------------------------
root="$work/root-dry"
bin="$work/bin-dry"
mkdir -p "$bin"
write_unified_fixture "$root" "$bin" "$work/systemd-dry/nopeus-updater.service"
proxy_route="$work/proxy-dynamic/nopeus-business.yaml"
mkdir -p "$(dirname "$proxy_route")"
printf '# Nopeus managed existing-proxy route; do not edit\n{}\n' >"$proxy_route"
printf '# Nopeus managed existing-proxy override; do not edit\nservices: {}\n' >"$root/business/compose.proxy.yaml"
python3 - "$root/installation.json" "$proxy_route" "$root/business/compose.proxy.yaml" <<'PY'
import json, sys
path, route, override = sys.argv[1:]
data = json.load(open(path, encoding="utf-8"))
data["proxy"] = {
    "kind": "coolify-traefik",
    "dynamic_config": route,
    "compose_override": override,
}
with open(path, "w", encoding="utf-8") as handle:
    json.dump(data, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
: >"$FAKE_DOCKER_LOG"
"$cli" --install-root "$root" uninstall --dry-run >"$work/dry.out"
grep -Fq 'Nopeus uninstall plan' "$work/dry.out"
grep -Fq 'nopeus-unified-test-agent' "$work/dry.out"
grep -Fq 'Will keep' "$work/dry.out"
grep -Fq 'Will remove' "$work/dry.out"
grep -Fq 'Managed proxy files' "$work/dry.out"
grep -Fq 'external DNS records' "$work/dry.out"
[[ -f "$proxy_route" && -f "$root/business/compose.proxy.yaml" ]] || {
  echo 'dry run removed managed proxy files' >&2
  exit 1
}
if grep -Eq 'down |volume rm|image rm|rm -f ' "$FAKE_DOCKER_LOG"; then
  echo 'dry run issued a mutating Docker command' >&2
  cat "$FAKE_DOCKER_LOG" >&2
  exit 1
fi
[[ -f "$root/installation.json" && -f "$root/secrets/agent-token" ]] || { echo 'dry run removed local files' >&2; exit 1; }

# --- no terminal and no --yes: refusal, no mutation -------------------------
: >"$FAKE_DOCKER_LOG"
if "$cli" --install-root "$root" uninstall </dev/null >"$work/refuse.out" 2>&1; then
  echo 'uninstall without confirmation succeeded' >&2
  exit 1
fi
grep -Fq 'Refusing to uninstall without a terminal' "$work/refuse.out"
if grep -Eq 'down |volume rm|image rm|rm -f ' "$FAKE_DOCKER_LOG"; then
  echo 'refused uninstall issued a mutating Docker command' >&2
  exit 1
fi

# --- normal uninstall keeps data, secrets, backups and images ---------------
: >"$FAKE_DOCKER_LOG"
"$cli" --install-root "$root" uninstall --yes >"$work/normal.out"
grep -Fq 'down --remove-orphans' "$FAKE_DOCKER_LOG"
if grep -Fq 'down --volumes' "$FAKE_DOCKER_LOG"; then echo 'normal uninstall removed volumes' >&2; exit 1; fi
if grep -Fq 'volume rm' "$FAKE_DOCKER_LOG"; then echo 'normal uninstall called volume rm' >&2; exit 1; fi
if grep -Fq 'image rm' "$FAKE_DOCKER_LOG"; then echo 'normal uninstall removed images' >&2; exit 1; fi
[[ ! -e "$bin/nopeus" && ! -e "$bin/nopeus-agent" ]] || { echo 'normal uninstall left launchers' >&2; exit 1; }
[[ ! -e "$work/systemd-dry/nopeus-updater.service" ]] || { echo 'normal uninstall left updater unit' >&2; exit 1; }
[[ ! -e "$proxy_route" && ! -e "$root/business/compose.proxy.yaml" ]] || {
  echo 'normal uninstall left managed proxy files' >&2
  exit 1
}
[[ -f "$root/installation.json" && -f "$root/secrets/agent-token" && -d "$root/backups" ]] || { echo 'normal uninstall deleted kept data' >&2; exit 1; }
grep -Fq 'Data volumes, secrets, backups' "$work/normal.out"

# idempotent second normal uninstall
: >"$FAKE_DOCKER_LOG"
"$cli" --install-root "$root" uninstall --yes >"$work/normal2.out"
[[ -f "$root/installation.json" ]] || { echo 'second uninstall damaged install root' >&2; exit 1; }

# --- purge requires the exact phrase ---------------------------------------
root="$work/root-purge"
bin="$work/bin-purge"
mkdir -p "$bin"
write_unified_fixture "$root" "$bin" "$work/systemd-purge/nopeus-updater.service"
: >"$FAKE_DOCKER_LOG"
if "$cli" --install-root "$root" uninstall --purge </dev/null >"$work/purge-refuse.out" 2>&1; then
  echo 'purge without confirmation succeeded' >&2
  exit 1
fi
grep -Fq 'Refusing to purge without confirmation' "$work/purge-refuse.out"
if grep -Eq 'down |volume rm|image rm|rm -f ' "$FAKE_DOCKER_LOG"; then
  echo 'refused purge issued a mutating Docker command' >&2
  exit 1
fi

if "$cli" --install-root "$root" uninstall --purge --confirm 'delete nopeus' >"$work/purge-wrong.out" 2>&1; then
  echo 'wrong purge phrase succeeded' >&2
  exit 1
fi
grep -Fq 'Purge confirmation did not match' "$work/purge-wrong.out"

: >"$FAKE_DOCKER_LOG"
"$cli" --install-root "$root" uninstall --purge --confirm 'DELETE NOPEUS' >"$work/purge.out"
grep -Fq 'down --volumes' "$FAKE_DOCKER_LOG"
for volume in nopeus-unified-test-agent_pg-data nopeus-unified-test-business_dashboard-data; do
  grep -Fq "volume rm $volume" "$FAKE_DOCKER_LOG" || { echo "purge did not remove $volume" >&2; exit 1; }
done
if grep -Fq 'unrelated-volume' "$FAKE_DOCKER_LOG"; then echo 'purge touched an unrelated volume' >&2; exit 1; fi
grep -Fq 'image rm ghcr.io/nopeus-ai/nopeus-business-dashboard@sha256:' "$FAKE_DOCKER_LOG"
[[ ! -e "$root" ]] || { echo 'purge left the install root' >&2; exit 1; }
[[ ! -e "$work/systemd-purge/nopeus-updater.service" ]] || { echo 'purge left the updater unit' >&2; exit 1; }
grep -Fq 'services, data volumes, secrets, local backups, pinned images' "$work/purge.out"

# A purge must still finish when `compose down --volumes` already removed the
# planned volumes. "no such volume" is not a failed purge.
root="$work/root-purge-absent"
bin="$work/bin-purge-absent"
mkdir -p "$bin"
write_unified_fixture "$root" "$bin" "$work/systemd-purge-absent/nopeus-updater.service"
: >"$FAKE_DOCKER_LOG"
FAKE_VOLUMES_ABSENT=1 "$cli" --install-root "$root" uninstall --purge --confirm 'DELETE NOPEUS' >"$work/purge-absent.out"
grep -Fq 'Nopeus removed' "$work/purge-absent.out"
[[ ! -e "$root" ]] || { echo 'purge with already-removed volumes left the install root' >&2; exit 1; }
if grep -Fq 'volume rm ' "$FAKE_DOCKER_LOG"; then
  echo 'purge tried to remove an already-absent volume' >&2
  exit 1
fi

# idempotent purge: no installation, no failure
"$cli" --install-root "$root" uninstall --purge --confirm 'DELETE NOPEUS' >"$work/purge2.out"
grep -Fq 'No Nopeus installation found' "$work/purge2.out"

echo 'unified uninstall tests passed'
