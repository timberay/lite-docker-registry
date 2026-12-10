#!/usr/bin/env bash
# Automated check for script/ops/error_watch.sh against a throwaway production
# container built from this repository and a local fake webhook receiver.
# The test raises a real request exception and a real job failure from the
# outside (no app code change). Needs bash, curl, python3 and docker; nothing
# leaves 127.0.0.1. Removes its container, image tag and temp files on exit.
# Usage: script/ops/error_watch_test.sh   (exit 0 = all checks passed)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
watch="$here/error_watch.sh"
image=lite-docker-registry-error-watch-test:local
container=lite-docker-registry-error-watch-test-$$
work=$(mktemp -d)
receiver_pid=""

cleanup() {
  if [ -n "$receiver_pid" ]; then
    kill "$receiver_pid" 2>/dev/null || true
    wait "$receiver_pid" 2>/dev/null || true
  fi
  docker rm -f -v "$container" >/dev/null 2>&1 || true
  docker rmi "$image" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

python3 "$here/fake_webhook_receiver.py" "$work/port" "$work/received" &
receiver_pid=$!
for _ in $(seq 50); do
  [ -s "$work/port" ] && break
  sleep 0.1
done
touch "$work/received"
hook_url="http://127.0.0.1:$(cat "$work/port")/hook"

export NOTIFY_WEBHOOK_FILE="$work/webhook-url"
export NOTIFY_STATE_DIR="$work/notify"
export ERROR_WATCH_STATE_DIR="$work/watch"
printf '%s\n' "$hook_url" >"$NOTIFY_WEBHOOK_FILE"

# Production image and settings, without TLS, the recurring schedule (so no
# scheduled GC run races the GC age checks) or a master key.
docker build -q -t "$image" "$repo" >/dev/null
SECRET_KEY_BASE=$(python3 -c 'import secrets; print(secrets.token_hex(64))') \
  docker run -d --name "$container" -p 127.0.0.1::80 -e SECRET_KEY_BASE \
  -e SOLID_QUEUE_IN_PUMA=true -e SOLID_QUEUE_SKIP_RECURRING=true \
  -e RAILS_FORCE_SSL=false -e RAILS_ASSUME_SSL=false "$image" >/dev/null
app_url="http://127.0.0.1:$(docker port "$container" 80/tcp | head -n 1 | sed 's/.*://')"

failures=0
pass() { printf 'ok   - %s\n' "$1"; }
fail() {
  printf 'FAIL - %s\n' "$1"
  failures=$((failures + 1))
}

# wait_for <description> <command...>: retry the command for up to 120 s.
wait_for() {
  local desc=$1
  shift
  for _ in $(seq 240); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 0.5
  done
  printf 'gave up waiting for %s\n' "$desc"
  exit 1
}

queue_sql() { docker exec "$container" sqlite3 /rails/storage/production_queue.sqlite3 "$1"; }
app_error_lines() { docker logs "$container" 2>&1 | grep -c '"event":"app_error"' || true; }
log_line() { docker exec "$container" sh -c 'printf "%s\n" "$1" >/proc/1/fd/1' sh "$1"; }
rails_runner() { docker exec "$container" bin/rails runner "$1" >/dev/null 2>&1; }
finished_gc_runs() { queue_sql "SELECT count(*) FROM solid_queue_jobs WHERE class_name = 'CleanupOrphanedBlobsJob' AND finished_at IS NOT NULL"; }
failed_job_rows() { queue_sql 'SELECT count(*) FROM solid_queue_failed_executions'; }
# count_is <n> <counter command...>: the counter prints <n>.
count_is() { [ "$("${@:2}")" = "$1" ]; }

# run_watch: run the watcher once; sets status, the stdout in $work/stdout and
# the messages it delivered in $work/new.
run_watch() {
  local before
  before=$(wc -l <"$work/received")
  status=0
  "$watch" "$container" >"$work/stdout" 2>"$work/stderr" || status=$?
  tail -n +"$((before + 1))" "$work/received" | python3 -c '
import json, sys
for line in sys.stdin:
    print(json.loads(line)["text"])
' >"$work/new"
}

# expect_run <description> <expected exit> <expected "[check] STATE" list, sorted, comma-separated>
expect_run() {
  local desc=$1 want_exit=$2 want=$3 got
  got=$(sed -E 's/^(\[[^]]*\] [A-Z]+):.*/\1/' "$work/new" | sort | paste -sd, -)
  if [ "$status" -eq "$want_exit" ] && [ "$got" = "$want" ]; then
    pass "$desc (exit $status, sent: ${got:-nothing})"
  else
    fail "$desc (exit $status, want $want_exit; sent: ${got:-nothing}, want: ${want:-nothing})"
    sed 's/^/       /' "$work/stdout" "$work/stderr"
  fi
}

# expect_text <description> <check> <substring>: the message sent for <check> in the last run contains <substring>.
expect_text() {
  if grep -F "[$2] " "$work/new" | grep -qF -- "$3"; then
    pass "$1"
  else
    fail "$1: $(grep -F "[$2] " "$work/new" || echo 'no message')"
  fi
}

wait_for "the app to answer /up" curl -fsS -o /dev/null "$app_url/up"

# First run: nothing failed yet, and GC has never finished.
run_watch
expect_run "first run reports errors and job failures ok, GC never run critical" 0 \
  "[app-errors] OK,[gc-age] CRITICAL,[job-failures] OK"
expect_text "GC with no finished run is named as such" gc-age "no finished"

rails_runner 'CleanupOrphanedBlobsJob.perform_later'
wait_for "a finished GC run" count_is 1 finished_gc_runs
run_watch
expect_run "after a GC run GC is ok" 0 "[gc-age] OK"

# A real request exception: the repositories table is gone, so the catalog 500s.
docker exec "$container" sqlite3 /rails/storage/production.sqlite3 'ALTER TABLE repositories RENAME TO repositories_error_watch_test'
code=$(curl -s -o /dev/null -w '%{http_code}' "$app_url/v2/_catalog")
if [ "$code" = 500 ]; then
  pass "catalog request fails with 500"
else
  fail "catalog request fails with 500 (got $code)"
fi
wait_for "the request app_error line" count_is 1 app_error_lines
# Lines that are not a whole app_error JSON object must not count.
log_line 'prefix {"event":"app_error","error_class":"FakeError","source":"fake"}'
log_line '{"event":"app_error","source":"fake"}'
log_line '{"event":"app_error","error_class":"FakeError"}'
log_line '{"event":"other","error_class":"FakeError","source":"fake"}'
log_line '["app_error"]'
wait_for "the decoy lines" count_is 4 app_error_lines

# A failed send keeps the window, so the next run counts the same line again.
printf '%s\n' "${hook_url%/hook}/fail" >"$NOTIFY_WEBHOOK_FILE"
run_watch
expect_run "a failed send exits non-zero" 1 ""
printf '%s\n' "$hook_url" >"$NOTIFY_WEBHOOK_FILE"

run_watch
expect_run "the request exception is sent as an app-errors warning" 0 "[app-errors] WARNING"
expect_text "the warning counts exactly the one request exception" app-errors "1 app_error line"
expect_text "the warning names the class and source" app-errors \
  "ActiveRecord::StatementInvalid (application.action_dispatch) x1"

run_watch
expect_run "running again does not count the same line again" 0 "[app-errors] OK"
expect_text "the rerun reports no new app_error lines" app-errors "no new app_error lines"

# A real job failure: a job run with an argument its perform does not take.
rails_runner 'PruneOldEventsJob.perform_later(1)'
wait_for "the failed job row" count_is 1 failed_job_rows
wait_for "the job app_error line" count_is 5 app_error_lines
run_watch
expect_run "the job failure is sent as job-failures and app-errors warnings" 0 \
  "[app-errors] WARNING,[job-failures] WARNING"
expect_text "job-failures counts the row and names the latest job class" job-failures \
  "1 failed job(s) in solid_queue_failed_executions, latest PruneOldEventsJob"
expect_text "app-errors names the job exception and source" app-errors \
  "ArgumentError (application.solid_queue) x1"

# GC age: 59 minutes is still ok, 61 minutes is critical.
queue_sql "UPDATE solid_queue_jobs SET finished_at = datetime('now', '-59 minutes') WHERE class_name = 'CleanupOrphanedBlobsJob'"
run_watch
expect_run "GC finished 59 minutes ago sends no GC alert" 0 "[app-errors] OK"
if grep -q '^gc-age ok:' "$work/stdout"; then
  pass "GC 59 minutes ago is ok"
else
  fail "GC 59 minutes ago is ok: $(cat "$work/stdout")"
fi
queue_sql "UPDATE solid_queue_jobs SET finished_at = datetime('now', '-61 minutes') WHERE class_name = 'CleanupOrphanedBlobsJob'"
run_watch
expect_run "GC finished 61 minutes ago is sent as critical" 0 "[gc-age] CRITICAL"
expect_text "the GC alert gives the age" gc-age "61 minutes ago"

# A container that cannot be read is an error, not an ok.
container_saved=$container
container=lite-docker-registry-error-watch-test-missing-$$
run_watch
expect_run "a missing container exits non-zero and sends nothing" 1 ""
container=$container_saved

status=0
"$watch" >/dev/null 2>&1 || status=$?
if [ "$status" -eq 2 ]; then
  pass "no container argument exits 2"
else
  fail "no container argument exits 2 (got $status)"
fi

if [ "$failures" -ne 0 ]; then
  printf '%d check(s) failed\n' "$failures"
  exit 1
fi
printf 'all checks passed\n'
