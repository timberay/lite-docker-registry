#!/usr/bin/env bash
# Automated check for the systemd units in script/ops/systemd/ (OPS-05 L6).
# 1. systemd-analyze verify passes for the shipped units under a temporary
#    root that holds the installed scripts at their host paths.
# 2. It follows the install and removal steps of script/ops/systemd/README.md
#    as user units (systemctl --user) instead of system units: the host paths in
#    the units are rewritten into the temporary root and ops.env points the
#    scripts' state at it. Host system units are never touched.
# 3. After install it checks the timers' next runs (backup 02:00, monitors every
#    30 minutes), then a drop-in makes each timer fire once now. The alerts
#    must reach the local fake webhook receiver: the backup's own failure
#    alert naming the container that APP_CONTAINER_FILTER found, and the
#    run-status alerts of the two monitors (critical on a non-zero exit, ok
#    after a clean run).
# 4. After removal no unit file, drop-in or timer is left.
# It stops before starting when a user unit of the same name, a drop-in folder
# for one, or a loaded or active one already exists (checked once by running
# itself next to a drop-in it made), and it removes only files it created.
# The app container is stood in by a throwaway container of the image
# backup_test.sh already uses (pulled if absent, never removed here), named
# ldr-systemd-test-<random>. Needs bash, systemd with a running user manager,
# docker, curl, flock and python3. Removes only what this run made.
# Usage: script/ops/systemd_test.sh   (exit 0 = all checks passed)
set -euo pipefail
export LC_ALL=C

here=$(cd "$(dirname "$0")" && pwd)
units_src="$here/systemd"
run_id=$(python3 -I -c 'import secrets; print(secrets.token_hex(4))')
container=ldr-systemd-test-$run_id
image=restic/rest-server:0.14.0
user_units=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
units=(lite-docker-registry-backup lite-docker-registry-disk-monitor
  lite-docker-registry-error-watch)
work=$(mktemp -d)
root=$work/root
receiver_pid="" container_id="" installed=0
failures=0
# Files and folders this run created under $user_units, removed in reverse.
made=()

cleanup() {
  if [ "$installed" -eq 1 ]; then uninstall || true; fi
  if [ -n "$container_id" ]; then docker rm -f "$container_id" >/dev/null 2>&1 || true; fi
  if [ -n "$receiver_pid" ]; then
    kill "$receiver_pid" 2>/dev/null || true
    wait "$receiver_pid" 2>/dev/null || true
  fi
  remove_made
  rm -rf "$work"
}
trap cleanup EXIT

# remove_made: remove only what this run created (files, then their folders).
remove_made() {
  local i
  for ((i = ${#made[@]} - 1; i >= 0; i--)); do
    if [ -d "${made[i]}" ]; then rmdir "${made[i]}" || true; else rm -f "${made[i]}"; fi
  done
  made=()
}

# make_dir <dir>: create it (and its missing parents), recording each one made.
make_dir() {
  [ -d "$1" ] && return 0
  make_dir "$(dirname "$1")"
  mkdir "$1"
  made+=("$1")
}

check() { # check <description> <command...>
  local what=$1
  shift
  if "$@"; then
    echo "ok: $what"
  else
    echo "FAIL: $what"
    failures=$((failures + 1))
  fi
}

# wait_for <pattern>: wait up to 60 s for an alert line matching the pattern.
wait_for() {
  for _ in $(seq 600); do
    grep -q -- "$1" "$work/received" && return 0
    sleep 0.1
  done
  return 1
}

# Removal steps of README.md, as user units.
uninstall() {
  local u
  for u in "${units[@]}"; do
    systemctl --user disable --now "$u.timer" >/dev/null 2>&1 || true
    systemctl --user stop "$u.service" >/dev/null 2>&1 || true
  done
  remove_made
  systemctl --user daemon-reload
  systemctl --user reset-failed 'lite-docker-registry-*' || true
  installed=0
}

# Refuse to start when any unit of the same name exists for this user: a unit
# file or drop-in folder (also the lite-docker-registry-.<type>.d prefix one) in
# any user unit folder (systemd reports drop-ins only for units that have a
# unit file), or a unit systemd has loaded or that is active.
mapfile -t unit_paths < <(systemd-analyze --user unit-paths)
for u in "${units[@]}"; do
  for dir in "${unit_paths[@]}"; do
    for f in "$dir/$u.service" "$dir/$u.timer" "$dir/$u.service.d" "$dir/$u.timer.d" \
      "$dir/lite-docker-registry-.service.d" "$dir/lite-docker-registry-.timer.d"; do
      if [ -e "$f" ] || [ -L "$f" ]; then
        echo "$f already exists; not touching it"
        exit 1
      fi
    done
  done
  for unit in "$u.service" "$u.timer"; do
    state=$(systemctl --user show -P LoadState,ActiveState "$unit" | paste -sd' ')
    if [ "$state" != "not-found inactive" ]; then
      echo "user unit $unit already exists ($state); not touching it"
      exit 1
    fi
  done
done

# Self-check of the refusal above: with an existing drop-in folder a second run
# must stop before touching anything, and the drop-in must stay as it was.
make_dir "$user_units/lite-docker-registry-backup.timer.d"
keep="$user_units/lite-docker-registry-backup.timer.d/keep.conf"
keep_text='[Timer]
# not made by the test run under check'
printf '%s\n' "$keep_text" >"$keep"
made+=("$keep")
refusal=$("$0" 2>&1) && refusal_rc=0 || refusal_rc=$?
refused() { [ "$refusal_rc" -ne 0 ] && grep -q 'timer.d already exists; not touching it' <<<"$refusal"; }
kept() { [ "$(cat "$keep")" = "$keep_text" ] && [ "$(ls -A "$(dirname "$keep")")" = keep.conf ]; }
check "a run with an existing drop-in stops before starting (exit $refusal_rc)" refused
check "the existing drop-in is left as it was" kept
remove_made

# The scripts at their host paths, for verify and (rewritten) for the run.
# verify --root also needs systemd's own units and the /bin/sh the units call.
install -d "$root/usr/local/lib/lite-docker-registry" "$root/etc/systemd/system" \
  "$root/usr/lib/systemd" "$root/bin"
cp -a /usr/lib/systemd/system "$root/usr/lib/systemd/"
cp -L /bin/sh "$root/bin/sh"
install -m 0755 "$here"/notify.sh "$here"/backup.sh "$here"/disk_monitor.sh \
  "$here"/error_watch.sh "$root/usr/local/lib/lite-docker-registry/"
unit_files=()
for u in "${units[@]}"; do
  install -m 0644 "$units_src/$u.service" "$units_src/$u.timer" "$root/etc/systemd/system/"
  unit_files+=("$root/etc/systemd/system/$u.service" "$root/etc/systemd/system/$u.timer")
done
verify_out=$(systemd-analyze verify --root="$root" "${unit_files[@]}" 2>&1) &&
  verify_rc=0 || verify_rc=$?
check "systemd-analyze verify of the shipped units (exit $verify_rc)" \
  test "$verify_rc" -eq 0 -a -z "$verify_out"
[ -z "$verify_out" ] || printf '%s\n' "$verify_out"

# Fake receiver and the stand-in app container.
python3 "$here/fake_webhook_receiver.py" "$work/port" "$work/received" &
receiver_pid=$!
for _ in $(seq 50); do
  [ -s "$work/port" ] && break
  sleep 0.1
done
touch "$work/received"
container_id=$(docker run -d --name "$container" --entrypoint sleep "$image" 600)

# Install steps of README.md with every host path moved under $root.
install -d -m 0700 "$root/etc/lite-docker-registry" "$root/var/lib/lite-docker-registry"
(umask 077 && printf 'http://127.0.0.1:%s/hook\n' "$(cat "$work/port")" \
  >"$root/etc/lite-docker-registry/webhook-url")
(umask 077 && cat >"$root/etc/lite-docker-registry/ops.env" <<EOF
APP_CONTAINER_FILTER=name=^$container\$
DISK_TRANSIENT_GIB=0
DISK_WARN_PCT=1
DISK_CRIT_PCT=2
STORAGE_DIR=$root/storage
DOCKER_ROOT=$root/storage
RESTIC_REPOSITORY=$work/no-restic-repository
RESTIC_PASSWORD_FILE=$work/no-restic-password
NOTIFY_WEBHOOK_FILE=$root/etc/lite-docker-registry/webhook-url
NOTIFY_STATE_DIR=$root/var/lib/lite-docker-registry/notify
BACKUP_EXCEPTIONS_FILE=$root/etc/lite-docker-registry/backup-malformed-refs
BACKUP_LAST_SUCCESS_FILE=$root/var/lib/lite-docker-registry/backup-last-success
DB_SIZE_LOG_FILE=$root/var/lib/lite-docker-registry/db-size.log
ERROR_WATCH_STATE_DIR=$root/var/lib/lite-docker-registry/error-watch
EOF
)
make_dir "$user_units"
installed=1
# systemctl enable creates this folder when missing; disable leaves it.
[ -d "$user_units/timers.target.wants" ] || made+=("$user_units/timers.target.wants")
for u in "${units[@]}"; do
  for ext in service timer; do
    made+=("$user_units/$u.$ext")
    sed -e "s#/usr/local/lib/lite-docker-registry#$root/usr/local/lib/lite-docker-registry#g" \
      -e "s#/etc/lite-docker-registry#$root/etc/lite-docker-registry#g" \
      -e "s#/var/lib/lite-docker-registry#$root/var/lib/lite-docker-registry#g" \
      "$units_src/$u.$ext" >"$user_units/$u.$ext"
  done
done
systemctl --user daemon-reload
systemctl --user enable --now "${units[@]/%/.timer}" >/dev/null 2>&1

next() { # next <unit>: the timer's next run, local time HH:MM:SS
  local usec
  usec=$(systemctl --user show -P NextElapseUSecRealtime "$1.timer")
  date -d "$usec" +%T
}
check "backup timer next runs at 02:00:00 ($(next lite-docker-registry-backup))" \
  test "$(next lite-docker-registry-backup)" = 02:00:00
for u in lite-docker-registry-disk-monitor lite-docker-registry-error-watch; do
  t=$(next "$u")
  check "$u timer next runs on the hour or half hour ($t)" \
    test "${t#*:}" = 00:00 -o "${t#*:}" = 30:00
done

# Fire each timer once now.
for u in "${units[@]}"; do
  make_dir "$user_units/$u.timer.d"
  made+=("$user_units/$u.timer.d/fire-now.conf")
  printf '[Timer]\nOnCalendar=\nOnActiveSec=1s\nAccuracySec=1s\n' \
    >"$user_units/$u.timer.d/fire-now.conf"
done
systemctl --user daemon-reload
systemctl --user restart "${units[@]/%/.timer}"

short_id=${container_id:0:12}
check "backup alert names the container found by APP_CONTAINER_FILTER" \
  wait_for "\[backup\] CRITICAL: container $short_id has no /rails/storage mount"
# The storage folder does not exist yet: disk_monitor.sh exits 2 and sends nothing.
check "disk monitor's non-zero exit is alerted" \
  wait_for '\[disk-monitor-run\] CRITICAL: .*exit-code (exit status 2)'
check "error watch's non-zero exit is alerted" \
  wait_for '\[error-watch-run\] CRITICAL: .*exit-code (exit status 1)'
check "backup has no run-status alert (backup.sh alerts on its own)" \
  sh -c "! grep -q '\[backup-run\]' '$work/received'"

# A clean monitor run, started by hand as README.md says, turns run status ok.
install -d "$root/storage"
for db in production production_cache production_queue production_cable; do
  : >"$root/storage/$db.sqlite3"
done
date +%s >"$root/var/lib/lite-docker-registry/backup-last-success"
systemctl --user start lite-docker-registry-disk-monitor.service || true
check "disk monitor's clean run is alerted ok" \
  wait_for '\[disk-monitor-run\] OK: .*success (exit status 0)'
check "disk monitor's own alert arrives" wait_for '\[disk-volume\] CRITICAL'

uninstall
check "no unit file or drop-in left in $user_units" \
  sh -c "! ls -d '$user_units'/lite-docker-registry-* 2>/dev/null | grep -q ."
check "no timer left (list-timers --all)" \
  sh -c "systemctl --user list-timers --all 'lite-docker-registry-*' | grep -qx '0 timers listed.'"
check "no unit file left (list-unit-files)" \
  sh -c "systemctl --user list-unit-files 'lite-docker-registry-*' | grep -qx '0 unit files listed.'"

if [ "$failures" -ne 0 ]; then
  echo "$failures check(s) failed; alerts received:"
  cat "$work/received"
  exit 1
fi
echo "all checks passed"
