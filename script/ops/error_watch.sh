#!/usr/bin/env bash
# Watch the app container for app errors, failed jobs and a stopped GC, and
# alert through notify.sh (OPS-05 L5, self-hosted error collection).
# Read-only: it reads the container log and the queue DB, never writes them.
#
# Usage: error_watch.sh <container>
#   container  the running app container (Compose: lite-docker-registry-app-1)
#
# Checks, each sent through notify.sh under its own check name:
#   app-errors    app_error lines (config/initializers/error_log.rb) logged
#                 since the last run: warning when any, else ok. A line counts
#                 only when the whole line parses as a JSON object with
#                 "event":"app_error" and string error_class and source.
#   app-container whether the container is the one the last run read:
#                 warning once when it was replaced, else ok.
#   job-failures  rows in solid_queue_failed_executions: warning when any,
#                 naming the job class of the latest failure, else ok.
#   gc-age        time since the last finished CleanupOrphanedBlobsJob
#                 (solid_queue_jobs.finished_at; Solid Queue keeps finished
#                 jobs for 1 day): critical when over 1 hour or none, else ok.
#
# The log is read in windows: each run reads up to now (docker logs --until)
# and, once its app-container and app-errors results are sent or not needed,
# records the container
# ID and the next nanosecond as the next run's --since, so a line is counted by
# one run only. A missing container or a failed read or send exits non-zero
# and keeps the record, so the next run reads that window again. The first run
# (no record) reads the log from the container's start, errors already logged
# included. When the container ID differs from the record (the container was
# replaced), the new container is read from its start, and app-container is
# sent as warning, saying the previous container's log after the recorded
# boundary may not have been collected. It is a check of its own, so it
# arrives even while app-errors stays warning. If that send fails, the new ID
# is not recorded and the next run sends it again. Every replacement sends
# its warning, even one found by the run right after an earlier replacement
# warning: the run first clears notify.sh's last app-container state, unless
# the warning for this same container ID was already sent (app-container.notified),
# so a replacement whose log read or app-errors send keeps failing is warned
# about once, not on every run. The next
# run without a replacement returns app-container to ok, so a deploy that
# replaces the container sends two app-container alerts (warning, then ok).
#
# Limits:
# - notify.sh sends a state again only when it changes or after 24 hours
#   (plan 5.1 noise policy). While app-errors stays warning, new errors are
#   not alerted again until it returns to ok or 24 hours pass; their lines stay
#   in the container log.
# - An exception message logged by Rails can itself hold a line that is a
#   whole app_error JSON object. The log alone gives no way to tell that line
#   from the subscriber's own line, so it is counted as an app error.
#
# Environment:
#   ERROR_WATCH_STATE_DIR  log window record and the container ID last warned
#     about as a replacement (default /var/lib/lite-docker-registry/error-watch)
#   NOTIFY_WEBHOOK_FILE, NOTIFY_STATE_DIR  passed on to notify.sh; a
#     replacement run removes app-container.state from NOTIFY_STATE_DIR
#     (default /var/lib/lite-docker-registry/notify)
#
# Exit status: 0 all read and sent; 1 a read or send failed (the other checks
# still run); 2 usage error. Needs bash, docker and python3 on the host and
# sqlite3 in the app image.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
state_dir=${ERROR_WATCH_STATE_DIR:-/var/lib/lite-docker-registry/error-watch}
queue_db=/rails/storage/production_queue.sqlite3
gc_max_age=3600

if [ "$#" -ne 1 ]; then
  echo "usage: error_watch.sh <container>" >&2
  exit 2
fi
container=$1
status=0

# notify <check> <state> <message>: print the result and send it.
notify() {
  printf '%s %s: %s\n' "$1" "$2" "$3"
  "$here/notify.sh" "$1" "$2" "$3"
}

# ns_to_docker <nanoseconds>: the seconds.nanoseconds form docker logs takes.
ns_to_docker() { printf '%s.%s' "${1:0:${#1}-9}" "${1: -9}"; }

umask 077
mkdir -p "$state_dir"
window_file="$state_dir/app-errors.window"
notified_file="$state_dir/app-container.notified"
until_ns=$(date +%s%N)

# --- app-errors: app_error lines in the log window ---------------------------
parse_app_errors='
import collections, json, sys
counts = collections.Counter()
for raw in sys.stdin.buffer:
    try:
        entry = json.loads(raw)
    except (ValueError, RecursionError):
        continue
    if (isinstance(entry, dict) and entry.get("event") == "app_error"
            and isinstance(entry.get("error_class"), str)
            and isinstance(entry.get("source"), str)):
        counts["%s (%s)" % (entry["error_class"], entry["source"])] += 1
print(sum(counts.values()))
print(", ".join("%s x%d" % item for item in counts.most_common()))
'
if container_id=$(docker inspect --type container --format '{{.Id}}' "$container" 2>/dev/null); then
  last_id="" last_ns=""
  if [ -r "$window_file" ]; then
    read -r last_id last_ns <"$window_file" || true
  fi
  since_args=()
  container_sent=0
  if [ -n "$last_id" ] && [ "$last_id" != "$container_id" ]; then
    # Forget the last app-container state so notify.sh sends this warning
    # even right after an earlier replacement warning, unless this container
    # was already warned about.
    notified=""
    if [ -r "$notified_file" ]; then
      read -r notified <"$notified_file" || true
    fi
    if [ "$notified" != "$container_id" ]; then
      rm -f "${NOTIFY_STATE_DIR:-/var/lib/lite-docker-registry/notify}/app-container.state"
    fi
    notify app-container warning "container replaced (now ${container_id:0:12}), so the previous container's log after $(date -u -d "@${last_ns:0:${#last_ns}-9}" +%FT%TZ) may not have been collected" || container_sent=$?
    if [ "$container_sent" -eq 0 ]; then
      printf '%s\n' "$container_id" >"$notified_file.tmp"
      mv "$notified_file.tmp" "$notified_file"
    fi
  else
    [ -n "$last_id" ] && since_args=(--since "$(ns_to_docker "$last_ns")")
    notify app-container ok "watching container ${container_id:0:12}" || container_sent=$?
  fi
  if summary=$(docker logs "${since_args[@]}" --until "$(ns_to_docker "$until_ns")" \
    "$container_id" 2>&1 | python3 -I -c "$parse_app_errors"); then
    count=${summary%%$'\n'*}
    sent=0
    if [ "$count" -gt 0 ]; then
      notify app-errors warning "$count app_error line(s) in the container log: ${summary#*$'\n'}" || sent=$?
    else
      notify app-errors ok "no new app_error lines" || sent=$?
    fi
    if [ "$sent" -eq 0 ] && [ "$container_sent" -eq 0 ]; then
      printf '%s %s\n' "$container_id" "$((until_ns + 1))" >"$window_file.tmp"
      mv "$window_file.tmp" "$window_file"
    else
      status=1
    fi
  else
    echo "error_watch.sh: reading the log of $container failed" >&2
    status=1
  fi
else
  echo "error_watch.sh: container not found: $container" >&2
  status=1
fi

# --- job-failures and gc-age: one read-only query of the queue DB -------------
queue_sql="
SELECT (SELECT count(*) FROM solid_queue_failed_executions),
       coalesce((SELECT j.class_name FROM solid_queue_failed_executions f
                 JOIN solid_queue_jobs j ON j.id = f.job_id
                 ORDER BY f.id DESC LIMIT 1), ''),
       coalesce((SELECT CAST((julianday('now') - julianday(max(finished_at))) * 86400 AS INTEGER)
                 FROM solid_queue_jobs
                 WHERE class_name = 'CleanupOrphanedBlobsJob' AND finished_at IS NOT NULL), '');"
if row=$(docker exec "$container" sqlite3 -readonly -batch "$queue_db" "$queue_sql"); then
  IFS='|' read -r failed latest_class gc_age <<<"$row"

  if [ "$failed" -gt 0 ]; then
    notify job-failures warning \
      "$failed failed job(s) in solid_queue_failed_executions, latest $latest_class" || status=1
  else
    notify job-failures ok "no failed jobs" || status=1
  fi

  if [ -z "$gc_age" ]; then
    notify gc-age critical "no finished CleanupOrphanedBlobsJob run in the queue DB" || status=1
  elif [ "$gc_age" -gt "$gc_max_age" ]; then
    notify gc-age critical "last CleanupOrphanedBlobsJob run finished $((gc_age / 60)) minutes ago" || status=1
  else
    notify gc-age ok "last CleanupOrphanedBlobsJob run finished $((gc_age / 60)) minutes ago" || status=1
  fi
else
  echo "error_watch.sh: reading the queue DB of $container failed" >&2
  status=1
fi

exit "$status"
