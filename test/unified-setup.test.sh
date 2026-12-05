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

import pathlib
import tempfile

root = pathlib.Path(tempfile.mkdtemp())
(root / "business").mkdir()
inst = {"business": {"compose": str(root / "business" / "compose.yaml")}}
cli.write_caddyfile(inst, "dash.example.com")
text = (root / "business" / "Caddyfile").read_text()
assert "reverse_proxy dashboard:8080" in text
assert text.startswith("# Nopeus managed TLS proxy")
print("setup validation ok")
PY

echo "unified setup tests passed"
