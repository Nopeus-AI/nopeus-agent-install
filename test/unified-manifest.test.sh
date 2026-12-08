#!/usr/bin/env bash
set -euo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=unified-fixture.sh
source "$repo/test/unified-fixture.sh"

root="$(mktemp -d)"
work="$(mktemp -d)"
trap 'rm -rf -- "$root" "$work"' EXIT
bin="$work/bin"
mkdir -p "$bin"
write_unified_fixture "$root" "$bin"
cli="$repo/unified/nopeus"

# Make any accidental Docker call fail loudly.
cat >"$bin/docker" <<'EOF'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$FAKE_DOCKER_LOG"
exit 97
EOF
chmod +x "$bin/docker"
export PATH="$bin:$PATH"
export FAKE_DOCKER_LOG="$work/docker.log"

before="$(cd "$root" && find . -type f -print0 | sort -z | xargs -0 sha256sum)"

"$cli" --install-root "$root" update --check --manifest "$repo/unified/release-manifest.example.json" --json >"$work/same.json"
python3 - "$work/same.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data['current_release'] == '2026.12.32-pilot', data
assert data['available_release'] == '2026.12.32-pilot', data
assert data['update_available'] is False, data
assert data['compatible'] is True, data
assert 'agent_apps_runtime' in data['available_images'], data
assert data['available_images']['agent_apps_runtime'] == data['current_images']['agent_apps_runtime'], data
print('same-release check ok')
PY

python3 - "$repo/unified/release-manifest.example.json" "$work/new.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
data['release'] = '2099.01.01-pilot'
json.dump(data, open(sys.argv[2], 'w'))
PY
"$cli" --install-root "$root" update --check --manifest "$work/new.json" --json >"$work/new.out"
python3 - "$work/new.out" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data['update_available'] is True, data
assert data['available_release'] == '2099.01.01-pilot', data
print('new-release check ok')
PY

python3 - "$repo/unified/release-manifest.example.json" "$work/incompatible.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
data['release'] = '2099.01.01-pilot'
data['compatibility']['min_installer'] = '9.0.0'
json.dump(data, open(sys.argv[2], 'w'))
PY
"$cli" --install-root "$root" update --check --manifest "$work/incompatible.json" --json >"$work/incompatible.out"
python3 - "$work/incompatible.out" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data['compatible'] is False, data
assert any('older than required' in note for note in data['notes']), data
print('incompatibility report ok')
PY

python3 - "$repo/unified/release-manifest.example.json" "$work/unpinned.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
data['release'] = '2099.01.01-pilot'
data['images']['agent_core'] = 'ghcr.io/nopeus-ai/nopeus-agent-core:latest'
json.dump(data, open(sys.argv[2], 'w'))
PY
if "$cli" --install-root "$root" update --check --manifest "$work/unpinned.json" >"$work/unpinned.out" 2>"$work/unpinned.err"; then
  echo 'unpinned image was accepted' >&2
  exit 1
fi
grep -Fq 'pinned by sha256 digest' "$work/unpinned.err"

# The apps-runtime image is required in a release manifest, exactly like media.
python3 - "$repo/unified/release-manifest.example.json" "$work/no-apps.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
data['release'] = '2099.01.01-pilot'
del data['images']['agent_apps_runtime']
json.dump(data, open(sys.argv[2], 'w'))
PY
if "$cli" --install-root "$root" update --check --manifest "$work/no-apps.json" >"$work/no-apps.out" 2>"$work/no-apps.err"; then
  echo 'manifest without agent_apps_runtime was accepted' >&2
  exit 1
fi
grep -Fq 'agent_apps_runtime' "$work/no-apps.err"

# Installations created before apps-runtime existed still load and check; the
# first `nopeus update` backfills the image from the release manifest.
cp "$root/installation.json" "$work/installation.json.bak"
python3 - "$root/installation.json" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
del data['images']['agent_apps_runtime']
json.dump(data, open(path, 'w'))
PY
"$cli" --install-root "$root" update --check --manifest "$repo/unified/release-manifest.example.json" --json >"$work/legacy.json"
python3 - "$work/legacy.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data['compatible'] is True, data
assert 'agent_apps_runtime' not in data['current_images'], data
assert 'agent_apps_runtime' in data['available_images'], data
print('legacy installation check ok')
PY
cp "$work/installation.json.bak" "$root/installation.json"

python3 - "$repo/unified/release-manifest.example.json" "$work/unknown.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
data['release'] = '2099.01.01-pilot'
data['images']['surprise'] = data['images']['agent_core']
json.dump(data, open(sys.argv[2], 'w'))
PY
if "$cli" --install-root "$root" update --check --manifest "$work/unknown.json" >"$work/unknown.out" 2>"$work/unknown.err"; then
  echo 'unknown image key was accepted' >&2
  exit 1
fi
grep -Fq 'unknown images' "$work/unknown.err"

after="$(cd "$root" && find . -type f -print0 | sort -z | xargs -0 sha256sum)"
[[ "$before" == "$after" ]] || { echo 'update --check changed installation files' >&2; exit 1; }
[[ ! -s "$FAKE_DOCKER_LOG" ]] || { echo 'update --check called Docker' >&2; cat "$FAKE_DOCKER_LOG" >&2; exit 1; }

echo 'unified manifest tests passed'
