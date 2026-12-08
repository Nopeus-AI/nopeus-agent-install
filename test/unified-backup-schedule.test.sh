#!/usr/bin/env bash
# Automated daily backup schedule: systemd units, cron fallback, status,
# disable cleanup and secret hygiene. Everything is written under a temporary
# root so the host /etc and systemd are never touched.
set -euo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=unified-fixture.sh
source "$repo/test/unified-fixture.sh"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
root="$work/root"
bin="$work/bin"
units="$work/units"
mkdir -p "$units" "$work/path"
write_unified_fixture "$root" "$bin"

# Any accidental systemctl call is recorded and fails the assertion below.
cat >"$work/path/systemctl" <<EOF
#!/usr/bin/env bash
printf 'systemctl %s\n' "\$*" >> "$work/systemctl.log"
exit 0
EOF
chmod +x "$work/path/systemctl"
export PATH="$work/path:$PATH"
: >"$work/systemctl.log"

# A previous backup must be visible in status.
mkdir -p "$root/backups/20261208T030000Z"
cat >"$root/backups/20261208T030000Z/backup.json" <<'JSON'
{"schema":"nopeus.unified-backup/v1","created_at":"2026-12-08T03:00:00Z"}
JSON

cli="$root/nopeus"

# Invalid input is rejected before writing anything.
if "$cli" --install-root "$root" backup-schedule enable --time 25:99 --systemd-dir "$units" >"$work/bad.out" 2>&1; then
  echo 'invalid backup time was accepted' >&2
  exit 1
fi
grep -Fq 'Invalid backup time' "$work/bad.out"
if "$cli" --install-root "$root" backup-schedule enable --retention-days -1 --systemd-dir "$units" >"$work/bad-days.out" 2>&1; then
  echo 'negative retention days were accepted' >&2
  exit 1
fi
grep -Fq 'Retention days must be an integer' "$work/bad-days.out"

# Enable writes real systemd units and a state file with no secrets.
"$cli" --install-root "$root" backup-schedule enable \
  --time 04:15 --retention-days 30 --systemd-dir "$units" >"$work/enable.out"
service="$units/nopeus-backup.service"
timer="$units/nopeus-backup.timer"
[[ -f "$service" && -f "$timer" ]] || { echo 'backup units were not written' >&2; exit 1; }
[[ "$(stat -c '%a' "$service")" == 644 ]] || { echo 'service mode is not 0644' >&2; exit 1; }
[[ "$(stat -c '%a' "$timer")" == 644 ]] || { echo 'timer mode is not 0644' >&2; exit 1; }

grep -Fq '[Service]' "$service"
grep -Fq 'Type=oneshot' "$service"
grep -Fq -- 'backup --scheduled' "$service"
grep -Fq 'NoNewPrivileges=true' "$service"
grep -Fq 'UMask=0077' "$service"
grep -Fq '/v1/retention/purge' "$service"
grep -Fq "ReadWritePaths=$root" "$service"
grep -Fq '[Timer]' "$timer"
grep -Fq 'OnCalendar=*-*-* 04:15:00' "$timer"
grep -Fq 'Persistent=true' "$timer"
grep -Fq 'Unit=nopeus-backup.service' "$timer"
grep -Fq 'WantedBy=timers.target' "$timer"
grep -Fq '# Nopeus unified automated backup' "$service"
grep -Fq '# Nopeus unified automated backup' "$timer"

# No secret value from the installation may appear in the scheduler files.
for secret_file in "$root"/secrets/*; do
  secret="$(cat "$secret_file")"
  if grep -Fq -- "$secret" "$service" "$timer"; then
    echo "secret from $secret_file leaked into a systemd unit" >&2
    exit 1
  fi
done
[[ ! -s "$work/systemctl.log" ]] || {
  echo 'hermetic --systemd-dir unexpectedly called systemctl' >&2
  cat "$work/systemctl.log" >&2
  exit 1
}

[[ "$(stat -c '%a' "$root/backup-schedule.json")" == 600 ]] || {
  echo 'backup-schedule.json is not mode 0600' >&2
  exit 1
}

# Status reports the schedule, next run, retention and latest backup.
"$cli" --install-root "$root" backup-schedule status >"$work/status.out"
grep -Fq 'Automated backups: enabled' "$work/status.out"
grep -Fq 'Schedule:          daily 04:15 (systemd)' "$work/status.out"
grep -Fq 'Retention purge:   30 days' "$work/status.out"
grep -Fq 'Core POST /v1/retention/purge' "$work/status.out"
grep -Fq 'Last backup:       2026-12-08T03:00:00Z' "$work/status.out"
grep -Eq 'Next run: +[0-9]{4}-[0-9]{2}-[0-9]{2}T04:15:00' "$work/status.out"

"$cli" --install-root "$root" --json backup-schedule status >"$work/status.json"
python3 - "$work/status.json" <<'PY'
import json, sys
status = json.load(open(sys.argv[1], encoding='utf-8'))
assert status['enabled'] is True, status
assert status['mode'] == 'systemd', status
assert status['time'] == '04:15', status
assert status['retention_days'] == 30, status
assert status['unit_present'] is True, status
assert status['last_backup'] == '2026-12-08T03:00:00Z', status
assert status['next_run'] and 'T04:15:00' in status['next_run'], status
print('backup schedule status ok')
PY

# Re-running enable is idempotent.
"$cli" --install-root "$root" backup-schedule enable \
  --time 04:15 --retention-days 30 --systemd-dir "$units" >"$work/enable2.out"
[[ -f "$service" && -f "$timer" ]] || { echo 'idempotent enable removed units' >&2; exit 1; }

# Unrelated units are never overwritten.
other="$work/other-units"
mkdir -p "$other"
printf '[Unit]\nDescription=unrelated\n' >"$other/nopeus-backup.timer"
if "$cli" --install-root "$root" backup-schedule enable --systemd-dir "$other" >"$work/refuse.out" 2>&1; then
  echo 'unrelated timer was overwritten' >&2
  exit 1
fi
grep -Fq 'Refusing to replace unrelated systemd unit' "$work/refuse.out"
grep -Fq 'Description=unrelated' "$other/nopeus-backup.timer"

# Disable removes the managed units and reports disabled.
"$cli" --install-root "$root" backup-schedule disable --systemd-dir "$units" >"$work/disable.out"
[[ ! -e "$service" && ! -e "$timer" ]] || { echo 'disable left backup units behind' >&2; exit 1; }
grep -Fq 'Automated backups disabled' "$work/disable.out"
"$cli" --install-root "$root" backup-schedule status >"$work/status-disabled.out"
grep -Fq 'Automated backups: disabled' "$work/status-disabled.out"
[[ ! -s "$work/systemctl.log" ]] || {
  echo 'hermetic --systemd-dir unexpectedly called systemctl during disable' >&2
  cat "$work/systemctl.log" >&2
  exit 1
}

# A cron.d file is used on hosts without systemd and stays secret-free.
cron="$work/cron/nopeus-backup"
mkdir -p "$work/cron"
"$cli" --install-root "$root" backup-schedule enable \
  --time 23:05 --retention-days 7 --cron-file "$cron" >"$work/cron-enable.out"
[[ -f "$cron" ]] || { echo 'cron fallback file was not written' >&2; exit 1; }
grep -Fq '# Nopeus unified automated backup' "$cron"
grep -Fq '5 23 * * * root' "$cron"
grep -Fq -- 'backup --scheduled' "$cron"
grep -Fq ">> $root/logs/backup-schedule.log 2>&1" "$cron"
for secret_file in "$root"/secrets/*; do
  secret="$(cat "$secret_file")"
  if grep -Fq -- "$secret" "$cron"; then
    echo "secret from $secret_file leaked into the cron file" >&2
    exit 1
  fi
done

"$cli" --install-root "$root" --json backup-schedule status >"$work/cron-status.json"
python3 - "$work/cron-status.json" <<'PY'
import json, sys
status = json.load(open(sys.argv[1], encoding='utf-8'))
assert status['enabled'] is True, status
assert status['mode'] == 'cron', status
assert status['time'] == '23:05', status
assert status['retention_days'] == 7, status
assert status['cron_present'] is True, status
assert status['unit_present'] is False, status
print('cron schedule status ok')
PY

"$cli" --install-root "$root" backup-schedule disable --cron-file "$cron" >"$work/cron-disable.out"
[[ ! -e "$cron" ]] || { echo 'cron disable left the file behind' >&2; exit 1; }
"$cli" --install-root "$root" --json backup-schedule status >"$work/final.json"
python3 - "$work/final.json" <<'PY'
import json, sys
status = json.load(open(sys.argv[1], encoding='utf-8'))
assert status['enabled'] is False, status
print('disable state ok')
PY

# Unit content also documents the retention purge route so operators can see
# what the scheduled run invokes without reading the CLI.
cli_text="$(cat "$repo/unified/nopeus")"
grep -Fq "/v1/retention/purge" <<<"$cli_text"
grep -Fq "/v1/compliance/purge" <<<"$cli_text"

echo 'unified backup schedule tests passed'
