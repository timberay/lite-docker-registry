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
#   db-growth         records the size of each of the 4 DBs (with -wal) once per
#                     local calendar date; warning while the main DB in the latest
#                     record is at least 2x the previous date's record.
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
#   DB_SIZE_LOG_FILE           "<YYYY-MM-DD> production=<bytes> production_cache=..." per date
#                              (default /var/lib/lite-docker-registry/db-size.log)
#   NOTIFY_WEBHOOK_FILE, NOTIFY_STATE_DIR  passed through to notify.sh
#
# Exit status: 0 all alerts sent or not needed; 1 an alert failed to send;
# 2 configuration error (nothing sent); 3 a measurement failed (that check sent
# nothing, the others ran).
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

die() {
  echo "disk_monitor.sh: $*" >&2
  exit 2
}
is_int() { [[ "$1" =~ ^[0-9]+$ ]]; }

is_int "$transient_gib" || die "DISK_TRANSIENT_GIB must be a whole number of GiB (plan 5.2)"
is_int "$warn_pct" || die "DISK_WARN_PCT must be a whole number"
is_int "$crit_pct" || die "DISK_CRIT_PCT must be a whole number"
is_int "$backup_max_age_hours" || die "BACKUP_MAX_AGE_HOURS must be a whole number"
# Settings are decimal even with a leading zero ("08" is 8, not bad octal).
transient_gib=$((10#$transient_gib)) warn_pct=$((10#$warn_pct)) crit_pct=$((10#$crit_pct))
backup_max_age_hours=$((10#$backup_max_age_hours))
[ -d "$storage_dir" ] || die "storage directory not found: $storage_dir"
[ -d "$docker_root" ] || die "Docker root not found: $docker_root"

# Devices of the directories the paths lead to, following symlinks as df does.
if ! storage_dev=$(stat -L -c %d -- "$storage_dir") || ! root_dev=$(stat -L -c %d -- "$docker_root"); then
  echo "disk_monitor.sh: cannot read the file system of $storage_dir or $docker_root" >&2
  exit 3
fi
separate_root=false
if [ "$storage_dev" != "$root_dev" ]; then
  separate_root=true
  root_transient_gib=${DOCKER_ROOT_TRANSIENT_GIB:-}
  is_int "$root_transient_gib" ||
    die "Docker root is a separate file system; DOCKER_ROOT_TRANSIENT_GIB must be a whole number of GiB (plan 5.2)"
  root_transient_gib=$((10#$root_transient_gib))
fi

# A check whose measurement fails sends nothing (not even ok) and the run exits 3.
measure_failed=0
measure_error() {
  echo "disk_monitor.sh: $*" >&2
  measure_failed=1
}

# file_bytes <file...>: sum of apparent sizes, missing files count as 0.
file_bytes() {
  local total=0 f size
  for f in "$@"; do
    [ -e "$f" ] || continue
    size=$(stat -L -c %s -- "$f") && is_int "$size" || return 1
    total=$((total + size))
  done
  echo "$total"
}

send_failed=0
notify() {
  "$here/notify.sh" "$@" || send_failed=1
}

# disk_check <check> <dir> <need bytes>
disk_check() {
  local check=$1 dir=$2 need=$3 out pct="" avail="" state=ok
  # No data row (empty or header-only output) leaves pct and avail empty.
  if out=$(df -P -B1 -- "$dir"); then
    read -r pct avail < <(awk 'NR == 2 { sub("%", "", $5); print $5, $4 }' <<<"$out") || true
  fi
  if ! is_int "$pct" || ! is_int "$avail"; then
    measure_error "cannot measure $check ($dir); nothing sent"
    return
  fi
  if [ "$pct" -ge "$crit_pct" ] || [ "$avail" -lt "$need" ]; then
    state=critical
  elif [ "$pct" -ge "$warn_pct" ]; then
    state=warning
  fi
  notify "$check" "$state" "$pct% used, $((avail / gib)) GiB free, need $((need / gib)) GiB free (warn $warn_pct%, critical $crit_pct%)"
}

# Size of each DB with its -wal, in the order of the daily record.
db_names=(production production_cache production_queue production_cable)
db_sizes=()
for name in "${db_names[@]}"; do
  if ! size=$(file_bytes "$storage_dir/$name.sqlite3" "$storage_dir/$name.sqlite3-wal"); then
    db_sizes=()
    break
  fi
  db_sizes+=("$size")
done

if [ "${#db_sizes[@]}" -eq "${#db_names[@]}" ]; then
  db_bytes=0
  for size in "${db_sizes[@]}"; do
    db_bytes=$((db_bytes + size))
  done
  disk_check disk-volume "$storage_dir" $((transient_gib * gib + db_bytes))
else
  measure_error "cannot measure the DB sizes in $storage_dir; disk-volume and db-growth not sent"
fi
if $separate_root; then
  disk_check disk-docker-root "$docker_root" $((root_transient_gib * gib))
fi

# Backup age. Only a whole file of one past epoch line, written as date +%s
# writes it (no leading zero, no more digits than shell arithmetic holds),
# counts as a backup.
now=$(date +%s)
last=""
if [ -r "$backup_file" ] && [ "$(wc -l <"$backup_file")" -le 1 ]; then
  last=$(<"$backup_file")
fi
if ! [[ "$last" =~ ^[1-9][0-9]{0,17}$ ]] || [ "$last" -gt "$now" ]; then
  notify backup-age critical "no valid last backup success record in $backup_file"
elif [ $((now - last)) -gt $((backup_max_age_hours * 3600)) ]; then
  notify backup-age critical "last backup succeeded $(((now - last) / 3600)) hours ago (limit $backup_max_age_hours)"
else
  notify backup-age ok "last backup succeeded $(((now - last) / 3600)) hours ago"
fi

# DB growth: one record per local calendar date with all 4 DB sizes; warn while
# the main DB in the latest record is at least 2x the previous date's record.
if [ "${#db_sizes[@]}" -eq "${#db_names[@]}" ]; then
  today=$(date +%F)
  mkdir -p "$(dirname "$db_size_log")"
  touch "$db_size_log"
  if [ "$(tail -n 1 "$db_size_log" | cut -d' ' -f1)" != "$today" ]; then
    record=$today
    for i in "${!db_names[@]}"; do
      record+=" ${db_names[i]}=${db_sizes[i]}"
    done
    printf '%s\n' "$record" >>"$db_size_log"
  fi
  prev="" latest=""
  read -r prev latest < <(tail -n 2 "$db_size_log" |
    awk '{ v = ($2 ~ /^production=(0|[1-9][0-9]*)$/) ? substr($2, 12) : "x"; printf "%s ", v } END { print "" }') || true
  if is_int "${latest:-}" && is_int "$prev" && [ "$prev" -gt 0 ] && [ "$latest" -ge $((prev * 2)) ]; then
    notify db-growth warning "main DB grew from $prev to $latest bytes since the previous date"
  else
    notify db-growth ok "main DB is ${db_sizes[0]} bytes"
  fi
fi

if [ "$measure_failed" -ne 0 ]; then
  exit 3
fi
exit "$send_failed"
