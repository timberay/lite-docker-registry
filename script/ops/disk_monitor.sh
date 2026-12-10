#!/usr/bin/env bash
# Disk, DB growth and backup age monitor for the registry host (OPS-05, plan 5.1).
# Run from a host timer; each check goes to notify.sh, which sends only on a
# state change and re-sends the same state at most once a day.
#
# Checks (notify.sh check names):
#   disk-volume       file system of the storage volume: warning at DISK_WARN_PCT
#                     use, critical at DISK_CRIT_PCT, and critical when free space
#                     is below DISK_TRANSIENT_GIB + the size of the 4 SQLite DBs
#                     (with -wal), i.e. what one backup's VACUUM INTO copies need.
#   disk-docker-root  Docker root, only when it is on another file system; same
#                     percentages, critical below DOCKER_ROOT_TRANSIENT_GIB free.
#   backup-age        critical when the last backup success is older than
#                     BACKUP_MAX_AGE_HOURS, or the record is missing or malformed.
#   db-growth         records the main DB size (with -wal) once a day; warning
#                     while the latest daily record is at least 2x the one before.
#
# Picking the GiB values from plan 5.2's table (row by L from decision D5, c, p):
# same file system -> DISK_TRANSIENT_GIB is the "one file system" cell of your
# path (Compose or Kamal); separate -> DISK_TRANSIENT_GIB is the "volume" cell and
# DOCKER_ROOT_TRANSIENT_GIB the "Docker root" cell of your path.
#
# Environment:
#   DISK_TRANSIENT_GIB         required, whole GiB, no default (see above)
#   DOCKER_ROOT_TRANSIENT_GIB  required only when Docker root is a separate file system
#   STORAGE_DIR                host path of the storage volume (default
#                              /var/lib/docker/volumes/lite_docker_registry_storage/_data;
#                              Compose prefixes the volume with its project name)
#   DOCKER_ROOT                default /var/lib/docker
#   DISK_WARN_PCT, DISK_CRIT_PCT  default 80, 90
#   BACKUP_LAST_SUCCESS_FILE   Unix epoch seconds on one line, written by the backup
#                              (default /var/lib/lite-docker-registry/backup-last-success)
#   BACKUP_MAX_AGE_HOURS       default 26
#   DB_SIZE_LOG_FILE           "<epoch> <bytes>" per day
#                              (default /var/lib/lite-docker-registry/db-size.log)
#   NOTIFY_WEBHOOK_FILE, NOTIFY_STATE_DIR  passed through to notify.sh
#
# Exit status: 0 all alerts sent or not needed; 1 an alert failed to send;
# 2 configuration error (nothing sent).
set -euo pipefail
export LC_ALL=C

here=$(cd "$(dirname "$0")" && pwd)
storage_dir=${STORAGE_DIR:-/var/lib/docker/volumes/lite_docker_registry_storage/_data}
docker_root=${DOCKER_ROOT:-/var/lib/docker}
warn_pct=${DISK_WARN_PCT:-80}
crit_pct=${DISK_CRIT_PCT:-90}
transient_gib=${DISK_TRANSIENT_GIB:-}
backup_file=${BACKUP_LAST_SUCCESS_FILE:-/var/lib/lite-docker-registry/backup-last-success}
backup_max_age_hours=${BACKUP_MAX_AGE_HOURS:-26}
db_size_log=${DB_SIZE_LOG_FILE:-/var/lib/lite-docker-registry/db-size.log}
gib=1073741824
day=86400

die() {
  echo "disk_monitor.sh: $*" >&2
  exit 2
}
is_int() { [[ "$1" =~ ^[0-9]+$ ]]; }

is_int "$transient_gib" || die "DISK_TRANSIENT_GIB must be a whole number of GiB (plan 5.2)"
is_int "$warn_pct" || die "DISK_WARN_PCT must be a whole number"
is_int "$crit_pct" || die "DISK_CRIT_PCT must be a whole number"
is_int "$backup_max_age_hours" || die "BACKUP_MAX_AGE_HOURS must be a whole number"
[ -d "$storage_dir" ] || die "storage directory not found: $storage_dir"
[ -d "$docker_root" ] || die "Docker root not found: $docker_root"

separate_root=false
if [ "$(stat -c %d "$storage_dir")" != "$(stat -c %d "$docker_root")" ]; then
  separate_root=true
  root_transient_gib=${DOCKER_ROOT_TRANSIENT_GIB:-}
  is_int "$root_transient_gib" ||
    die "Docker root is a separate file system; DOCKER_ROOT_TRANSIENT_GIB must be a whole number of GiB (plan 5.2)"
fi

# file_bytes <file...>: sum of apparent sizes, missing files count as 0.
file_bytes() {
  local total=0 f
  for f in "$@"; do
    [ -e "$f" ] && total=$((total + $(stat -c %s "$f")))
  done
  echo "$total"
}

send_failed=0
notify() {
  "$here/notify.sh" "$@" || send_failed=1
}

# disk_check <check> <dir> <need bytes>
disk_check() {
  local check=$1 dir=$2 need=$3 pct avail state=ok
  read -r pct avail < <(df -P -B1 "$dir" | awk 'NR == 2 { sub("%", "", $5); print $5, $4 }')
  if [ "$pct" -ge "$crit_pct" ] || [ "$avail" -lt "$need" ]; then
    state=critical
  elif [ "$pct" -ge "$warn_pct" ]; then
    state=warning
  fi
  notify "$check" "$state" "$pct% used, $((avail / gib)) GiB free, need $((need / gib)) GiB free (warn $warn_pct%, critical $crit_pct%)"
}

dbs=()
for name in production production_cache production_queue production_cable; do
  dbs+=("$storage_dir/$name.sqlite3" "$storage_dir/$name.sqlite3-wal")
done
db_bytes=$(file_bytes "${dbs[@]}")

disk_check disk-volume "$storage_dir" $((transient_gib * gib + db_bytes))
if $separate_root; then
  disk_check disk-docker-root "$docker_root" $((root_transient_gib * gib))
fi

# Backup age. Anything but a past epoch is treated as no backup.
now=$(date +%s)
last=""
[ -r "$backup_file" ] && read -r last <"$backup_file" || true
if ! is_int "$last" || [ "$last" -gt "$now" ]; then
  notify backup-age critical "no valid last backup success record in $backup_file"
elif [ $((now - last)) -gt $((backup_max_age_hours * 3600)) ]; then
  notify backup-age critical "last backup succeeded $(((now - last) / 3600)) hours ago (limit $backup_max_age_hours)"
else
  notify backup-age ok "last backup succeeded $(((now - last) / 3600)) hours ago"
fi

# Main DB growth: one record a day, warn while the latest doubled the previous.
main_bytes=$(file_bytes "$storage_dir/production.sqlite3" "$storage_dir/production.sqlite3-wal")
mkdir -p "$(dirname "$db_size_log")"
touch "$db_size_log"
last_time=$(tail -n 1 "$db_size_log" | cut -d' ' -f1)
if ! is_int "$last_time" || [ $((now - last_time)) -ge "$day" ]; then
  printf '%s %s\n' "$now" "$main_bytes" >>"$db_size_log"
fi
read -r prev latest < <(tail -n 2 "$db_size_log" | cut -d' ' -f2 | paste -sd' ' -)
if is_int "${latest:-}" && is_int "$prev" && [ "$prev" -gt 0 ] && [ "$latest" -ge $((prev * 2)) ]; then
  notify db-growth warning "main DB grew from $prev to $latest bytes in a day"
else
  notify db-growth ok "main DB is $main_bytes bytes"
fi

exit "$send_failed"
