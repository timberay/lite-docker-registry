#!/usr/bin/env bash
# Automated check for script/ops/disk_monitor.sh against a local fake webhook
# receiver (script/ops/fake_webhook_receiver.py). Lowers the thresholds through
# the environment; no root, no Docker, no network beyond 127.0.0.1.
# Usage: script/ops/disk_monitor_test.sh   (exit 0 = all checks passed)
set -euo pipefail
export LC_ALL=C

here=$(cd "$(dirname "$0")" && pwd)
monitor="$here/disk_monitor.sh"
work=$(mktemp -d)
other_fs=""
receiver_pid=""

cleanup() {
  if [ -n "$receiver_pid" ]; then
    kill "$receiver_pid" 2>/dev/null || true
    wait "$receiver_pid" 2>/dev/null || true
  fi
  rm -rf "$work"
  [ -z "$other_fs" ] || rm -rf "$other_fs"
}
trap cleanup EXIT

python3 "$here/fake_webhook_receiver.py" "$work/port" "$work/received" &
receiver_pid=$!
for _ in $(seq 50); do
  [ -s "$work/port" ] && break
  sleep 0.1
done
touch "$work/received"

export NOTIFY_WEBHOOK_FILE="$work/webhook-url"
export NOTIFY_STATE_DIR="$work/notify"
printf 'http://127.0.0.1:%s/hook\n' "$(cat "$work/port")" >"$NOTIFY_WEBHOOK_FILE"

mkdir -p "$work/storage" "$work/docker"
export STORAGE_DIR="$work/storage"
export DOCKER_ROOT="$work/docker"
export BACKUP_LAST_SUCCESS_FILE="$work/backup-last-success"
export DB_SIZE_LOG_FILE="$work/db-size.log"
export DISK_TRANSIENT_GIB=0
unset DOCKER_ROOT_TRANSIENT_GIB DISK_WARN_PCT DISK_CRIT_PCT BACKUP_MAX_AGE_HOURS

failures=0
pass() { printf 'ok   - %s\n' "$1"; }
fail() {
  printf 'FAIL - %s\n' "$1"
  failures=$((failures + 1))
}

# count <pattern>: received alerts whose text contains <pattern>.
count() { grep -cF -- "$1" "$work/received" || true; }

# run_monitor [VAR=value ...]: run the monitor with extra environment; sets $status.
status=0
run_monitor() {
  status=0
  env "$@" "$monitor" >"$work/stdout" 2>"$work/stderr" || status=$?
}

# expect <description> <pattern> <want count> [want exit]
expect() {
  local got
  got=$(count "$2")
  if [ "$got" -eq "$3" ] && [ "$status" -eq "${4:-0}" ]; then
    pass "$1 (exit $status, \"$2\" received $got)"
  else
    fail "$1 (exit $status want ${4:-0}; \"$2\" received $got, want $3)"
    sed 's/^/       /' "$work/stderr"
  fi
}

# pct_used <dir>: df's use% of the file system holding <dir>.
pct_used() { df -P "$1" | awk 'NR == 2 { sub("%", "", $5); print $5 }'; }
# avail_bytes <dir>: bytes available on the file system holding <dir>.
avail_bytes() { df -P -B1 "$1" | awk 'NR == 2 { print $4 }'; }

now=$(date +%s)
pct=$(pct_used "$STORAGE_DIR")
printf '%s\n' "$now" >"$BACKUP_LAST_SUCCESS_FILE"

# Baseline: thresholds above the current use, fresh backup -> every check ok.
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
expect "volume ok at default-like thresholds" "[disk-volume] OK" 1
expect "backup age ok with a fresh record" "[backup-age] OK" 1
expect "db growth ok on the first record" "[db-growth] OK" 1
expect "Docker root on the same file system is not checked twice" "[disk-docker-root]" 0

# Lowered thresholds: warning, then critical, one alert each.
run_monitor DISK_WARN_PCT="$pct" DISK_CRIT_PCT=$((pct + 1))
expect "use% at the lowered warning threshold sends one warning" "[disk-volume] WARNING" 1
run_monitor DISK_WARN_PCT="$pct" DISK_CRIT_PCT=$((pct + 1))
expect "same warning again sends nothing more" "[disk-volume] WARNING" 1
run_monitor DISK_WARN_PCT="$pct" DISK_CRIT_PCT="$pct"
expect "use% at the lowered critical threshold sends one critical" "[disk-volume] CRITICAL" 1
run_monitor DISK_WARN_PCT="$pct" DISK_CRIT_PCT="$pct"
expect "same critical again sends nothing more" "[disk-volume] CRITICAL" 1

# Free space below 5.2 transient need + DB copy sizes is critical even at low use%.
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
expect "back to ok below the use% thresholds" "[disk-volume] OK" 2
avail=$(avail_bytes "$STORAGE_DIR")
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2)) \
  DISK_TRANSIENT_GIB=$((avail / 1073741824 + 1))
expect "free space below the transient need is critical" "[disk-volume] CRITICAL" 2
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
expect "ok again once the need fits" "[disk-volume] OK" 3
# Sparse DB files: apparent size counts as the copy size, no real space used.
truncate -s $((avail / 2)) "$STORAGE_DIR/production.sqlite3"
truncate -s $((avail / 2)) "$STORAGE_DIR/production_cache.sqlite3-wal"
truncate -s 1048576 "$STORAGE_DIR/production_queue.sqlite3"
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
expect "free space below the DB copy size sum is critical" "[disk-volume] CRITICAL" 3
rm -f "$STORAGE_DIR"/production*
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
expect "ok again once the DB files are gone" "[disk-volume] OK" 4

# Backup age: move the last success back past 26 hours -> critical.
printf '%s\n' $((now - 25 * 3600)) >"$BACKUP_LAST_SUCCESS_FILE"
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
expect "backup 25 hours old is still ok" "[backup-age] CRITICAL" 0
printf '%s\n' $((now - 26 * 3600 - 60)) >"$BACKUP_LAST_SUCCESS_FILE"
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
expect "backup more than 26 hours old sends critical" "[backup-age] CRITICAL" 1
printf '%s\n' "$now" >"$BACKUP_LAST_SUCCESS_FILE"
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
expect "fresh backup again sends ok" "[backup-age] OK" 2

# A missing or malformed record is critical, like no backup at all.
for bad in missing empty text future; do
  case "$bad" in
  missing) rm -f "$BACKUP_LAST_SUCCESS_FILE" ;;
  empty) : >"$BACKUP_LAST_SUCCESS_FILE" ;;
  text) printf '2026-12-11T02:00:00Z\n' >"$BACKUP_LAST_SUCCESS_FILE" ;;
  future) printf '%s\n' $((now + 3600)) >"$BACKUP_LAST_SUCCESS_FILE" ;;
  esac
  before=$(count "[backup-age] CRITICAL")
  run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
  expect "$bad backup record sends critical" "[backup-age] CRITICAL" $((before + 1))
  printf '%s\n' "$now" >"$BACKUP_LAST_SUCCESS_FILE"
  run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
done

# DB growth: one record per day; the main DB at 2x the previous record warns.
lines=$(wc -l <"$DB_SIZE_LOG_FILE")
if [ "$lines" -eq 1 ]; then
  pass "runs within a day keep one size record"
else
  fail "runs within a day keep one size record (got $lines)"
fi
printf '%s %s\n' $((now - 25 * 3600)) 1000 >"$DB_SIZE_LOG_FILE"
truncate -s 1500 "$STORAGE_DIR/production.sqlite3"
truncate -s 499 "$STORAGE_DIR/production.sqlite3-wal"
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
expect "main DB under 2x in a day stays ok" "[db-growth] WARNING" 0
if [ "$(tail -n 1 "$DB_SIZE_LOG_FILE" | cut -d' ' -f2)" = 1999 ]; then
  pass "a day later the size (DB + WAL) is recorded"
else
  fail "a day later the size (DB + WAL) is recorded: $(tail -n 1 "$DB_SIZE_LOG_FILE")"
fi
printf '%s %s\n' $((now - 25 * 3600)) 1000 >"$DB_SIZE_LOG_FILE"
truncate -s 1501 "$STORAGE_DIR/production.sqlite3-wal"
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
expect "main DB at 2x in a day sends warning" "[db-growth] WARNING" 1
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
expect "warning holds until the next daily record" "[db-growth] OK" 1
printf '%s %s\n' $((now - 25 * 3600)) 0 >"$DB_SIZE_LOG_FILE"
run_monitor DISK_WARN_PCT=$((pct + 1)) DISK_CRIT_PCT=$((pct + 2))
expect "growth from an empty (0 byte) record is not a warning" "[db-growth] OK" 2
rm -f "$STORAGE_DIR"/production*

# Configuration errors exit 2 and send nothing.
total=$(wc -l <"$work/received")
run_monitor DISK_TRANSIENT_GIB=
expect "empty DISK_TRANSIENT_GIB exits 2" "[" "$total" 2
run_monitor DISK_TRANSIENT_GIB=2.5
expect "non-integer DISK_TRANSIENT_GIB exits 2" "[" "$total" 2
run_monitor STORAGE_DIR="$work/no-such-dir"
expect "missing storage directory exits 2" "[" "$total" 2

# Docker root on another file system: its own check, own need.
shm_dev=$(stat -c %d /dev/shm 2>/dev/null || echo none)
if [ "$shm_dev" != none ] && [ "$shm_dev" != "$(stat -c %d "$work")" ]; then
  other_fs=$(mktemp -d /dev/shm/disk-monitor-test.XXXXXX)
  run_monitor DOCKER_ROOT="$other_fs"
  expect "separate Docker root without DOCKER_ROOT_TRANSIENT_GIB exits 2" "[" "$total" 2
  opct=$(pct_used "$other_fs")
  run_monitor DOCKER_ROOT="$other_fs" DOCKER_ROOT_TRANSIENT_GIB=0 \
    DISK_WARN_PCT=$((opct > pct ? opct + 1 : pct + 1)) DISK_CRIT_PCT=101
  expect "separate Docker root gets its own check" "[disk-docker-root] OK" 1
  oavail=$(avail_bytes "$other_fs")
  run_monitor DOCKER_ROOT="$other_fs" DOCKER_ROOT_TRANSIENT_GIB=$((oavail / 1073741824 + 1)) \
    DISK_WARN_PCT=$((opct > pct ? opct + 1 : pct + 1)) DISK_CRIT_PCT=101
  expect "Docker root below its own need is critical" "[disk-docker-root] CRITICAL" 1
  expect "the volume stays ok meanwhile" "[disk-volume] CRITICAL" 3
else
  printf 'skip - Docker root on another file system: /dev/shm is not a separate file system\n'
fi

# A failed send makes the run exit non-zero.
printf 'http://127.0.0.1:%s/fail\n' "$(cat "$work/port")" >"$NOTIFY_WEBHOOK_FILE"
rm -rf "$NOTIFY_STATE_DIR"
run_monitor
if [ "$status" -eq 1 ]; then
  pass "failed send exits 1"
else
  fail "failed send exits 1 (exit $status)"
fi

if [ "$failures" -ne 0 ]; then
  printf '%d check(s) failed\n' "$failures"
  exit 1
fi
printf 'all checks passed\n'
