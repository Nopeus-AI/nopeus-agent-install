#!/usr/bin/env bash
set -euo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
status=0
for test in "$repo"/test/unified-manifest.test.sh \
            "$repo"/test/unified-install.test.sh \
            "$repo"/test/unified-business-v2.test.sh \
            "$repo"/test/unified-backup-schedule.test.sh \
            "$repo"/test/unified-setup.test.sh \
            "$repo"/test/unified-uninstall.test.sh \
            "$repo"/test/unified-updater.test.sh; do
  printf '\n== %s ==\n' "$(basename -- "$test")"
  if ! bash "$test"; then
    status=1
  fi
done
if ((status == 0)); then
  printf '\nAll unified tests passed.\n'
else
  printf '\nUnified tests failed.\n' >&2
fi
exit "$status"
