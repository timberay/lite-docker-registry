#!/usr/bin/env bash
# Automated check for script/ops/error_watch.sh against a throwaway production
# container built from this repository and a local fake webhook receiver.
# The test raises real request exceptions and a real job failure from the
# outside (no app code change). Needs bash, curl, python3 and docker; nothing
# leaves 127.0.0.1. The image tag and container name are unique to each run,
# and on exit it removes only the containers, image tag and temp files it
# created. ERROR_WATCH_TEST_RUN_ID fixes the names; the test uses it to check
# its own refusal to start over existing names.
# Usage: script/ops/error_watch_test.sh   (exit 0 = all checks passed)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
watch="$here/error_watch.sh"
run_id=${ERROR_WATCH_TEST_RUN_ID:-$(date +%s%N)-$$}
image=lite-docker-registry-error-watch-test:$run_id
container=lite-docker-registry-error-watch-test-$run_id
# Not created by the test's own run: they must survive its cleanup.
bystander_tag=lite-docker-registry-error-watch-test:$run_id-bystander
bystander=lite-docker-registry-error-watch-test-$run_id-bystander
work=$(mktemp -d)
receiver_pid=""
image_built=0
container_ids=()
own_tags=()
bystander_id=""
bystander_tag_made=0

cleanup_run() {
  local id
  for id in "${container_ids[@]}"; do
    docker rm -f -v "$id" >/dev/null 2>&1 || true
  done
  container_ids=()
  for id in "${own_tags[@]}"; do
    docker rmi "$id" >/dev/null 2>&1 || true
  done
  own_tags=()
  if [ "$image_built" -eq 1 ]; then
    docker rmi "$image" >/dev/null 2>&1 || true
    image_built=0
  fi
}

cleanup() {
  if [ -n "$receiver_pid" ]; then
    kill "$receiver_pid" 2>/dev/null || true
    wait "$receiver_pid" 2>/dev/null || true
  fi
  cleanup_run
  if [ -n "$bystander_id" ]; then
    docker rm -f -v "$bystander_id" >/dev/null 2>&1 || true
  fi
  if [ "$bystander_tag_made" -eq 1 ]; then
    docker rmi "$bystander_tag" >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

for name in "$image" "$bystander_tag"; do
  if docker image inspect "$name" >/dev/null 2>&1; then
    printf 'image %s already exists; not touching it\n' "$name"
    exit 1
  fi
done
for name in "$container" "$bystander"; do
  if docker container inspect "$name" >/dev/null 2>&1; then
    printf 'container %s already exists; not touching it\n' "$name"
    exit 1
  fi
done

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

# start_container [docker run options...]: run the production image under
# $container and wait for /up.
# Production settings without TLS, the recurring schedule (so no scheduled GC
# run races the GC age checks) or a master key.
start_container() {
  local id
  id=$(SECRET_KEY_BASE=$(python3 -c 'import secrets; print(secrets.token_hex(64))') \
    docker run -d "$@" --name "$container" -p 127.0.0.1::80 -e SECRET_KEY_BASE \
    -e SOLID_QUEUE_IN_PUMA=true -e SOLID_QUEUE_SKIP_RECURRING=true \
    -e RAILS_FORCE_SSL=false -e RAILS_ASSUME_SSL=false "$image")
  container_ids+=("$id")
  app_url="http://127.0.0.1:$(docker port "$container" 80/tcp | head -n 1 | sed 's/.*://')"
  wait_for "the app to answer /up" curl -fsS -o /dev/null "$app_url/up"
}

queue_sql() { docker exec "$container" sqlite3 /rails/storage/production_queue.sqlite3 "$1"; }
app_error_lines() { docker logs "$container" 2>&1 | grep -c '"event":"app_error"' || true; }
log_line() { docker exec "$container" sh -c 'printf "%s\n" "$1" >/proc/1/fd/1' sh "$1"; }
rails_runner() { docker exec "$container" bin/rails runner "$1" >/dev/null 2>&1; }
finished_gc_runs() { queue_sql "SELECT count(*) FROM solid_queue_jobs WHERE class_name = 'CleanupOrphanedBlobsJob' AND finished_at IS NOT NULL"; }
failed_job_rows() { queue_sql 'SELECT count(*) FROM solid_queue_failed_executions'; }
# count_is <n> <counter command...>: the counter prints <n>.
count_is() { [ "$("${@:2}")" = "$1" ]; }

# raise_request_exception <expected app_error lines after>: without the
# repositories table the catalog request 500s.
raise_request_exception() {
  local db=/rails/storage/production.sqlite3
  if [ "$(docker exec "$container" sqlite3 "$db" "SELECT count(*) FROM sqlite_master WHERE name = 'repositories'")" = 1 ]; then
    docker exec "$container" sqlite3 "$db" 'ALTER TABLE repositories RENAME TO repositories_error_watch_test'
  fi
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' "$app_url/v2/_catalog")
  if [ "$code" = 500 ]; then
    pass "catalog request fails with 500"
  else
    fail "catalog request fails with 500 (got $code)"
  fi
  wait_for "the request app_error line" count_is "$1" app_error_lines
}

# run_watch [container]: run the watcher once (default $container); sets
# status, the stdout in $work/stdout and the messages it delivered in $work/new.
run_watch() {
  local before
  before=$(wc -l <"$work/received")
  status=0
  "$watch" "${1:-$container}" >"$work/stdout" 2>"$work/stderr" || status=$?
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

# expect_no_text <description> <check> <substring>
expect_no_text() {
  if grep -F "[$2] " "$work/new" | grep -qF -- "$3"; then
    fail "$1: $(grep -F "[$2] " "$work/new")"
  else
    pass "$1"
  fi
}

window_id() { cut -d' ' -f1 "$ERROR_WATCH_STATE_DIR/app-errors.window"; }

docker build -q -t "$image" "$repo" >/dev/null
image_built=1
start_container

# An error logged before the watcher's first run.
raise_request_exception 1

# First run on a container that does not exist: an error, and no record.
run_watch "$container-missing"
expect_run "first run on a missing container exits non-zero and sends nothing" 1 ""
if [ -e "$ERROR_WATCH_STATE_DIR/app-errors.window" ]; then
  fail "first run on a missing container records no window"
else
  pass "first run on a missing container records no window"
fi

# First run reads the log from the container's start: the earlier error counts.
run_watch
expect_run "first run sends the error logged before it, job failures ok, GC never run critical" 0 \
  "[app-container] OK,[app-errors] WARNING,[gc-age] CRITICAL,[job-failures] OK"
expect_text "first run counts the one earlier request exception" app-errors \
  "1 app_error line(s) in the container log: ActiveRecord::StatementInvalid (application.action_dispatch) x1"
expect_text "GC with no finished run is named as such" gc-age "no finished"
if [ "$(window_id)" = "${container_ids[0]}" ]; then
  pass "the window records the container ID"
else
  fail "the window records the container ID: $(cat "$ERROR_WATCH_STATE_DIR/app-errors.window")"
fi

rails_runner 'CleanupOrphanedBlobsJob.perform_later'
wait_for "a finished GC run" count_is 1 finished_gc_runs
run_watch
expect_run "after a GC run GC is ok and the earlier error is not counted again" 0 \
  "[app-errors] OK,[gc-age] OK"

# Lines that are not a whole app_error JSON object must not count.
raise_request_exception 2
log_line 'prefix {"event":"app_error","error_class":"FakeError","source":"fake"}'
log_line '{"event":"app_error","source":"fake"}'
log_line '{"event":"app_error","error_class":"FakeError"}'
log_line '{"event":"other","error_class":"FakeError","source":"fake"}'
log_line '["app_error"]'
wait_for "the decoy lines" count_is 5 app_error_lines

# A failed send keeps the window, so the next run counts the same line again.
printf '%s\n' "${hook_url%/hook}/fail" >"$NOTIFY_WEBHOOK_FILE"
run_watch
expect_run "a failed send exits non-zero" 1 ""
printf '%s\n' "$hook_url" >"$NOTIFY_WEBHOOK_FILE"

run_watch
expect_run "the request exception is sent as an app-errors warning" 0 "[app-errors] WARNING"
expect_text "the warning counts exactly the one new request exception" app-errors \
  "1 app_error line(s) in the container log: ActiveRecord::StatementInvalid (application.action_dispatch) x1"

run_watch
expect_run "running again does not count the same line again" 0 "[app-errors] OK"
expect_text "the rerun reports no new app_error lines" app-errors "no new app_error lines"

# A real job failure: a job run with an argument its perform does not take.
rails_runner 'PruneOldEventsJob.perform_later(1)'
wait_for "the failed job row" count_is 1 failed_job_rows
wait_for "the job app_error line" count_is 6 app_error_lines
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

# A container that cannot be read is an error, not an ok, and keeps the window.
window_before=$(cat "$ERROR_WATCH_STATE_DIR/app-errors.window")
run_watch "$container-missing"
expect_run "a missing container exits non-zero and sends nothing" 1 ""
if [ "$(cat "$ERROR_WATCH_STATE_DIR/app-errors.window")" = "$window_before" ]; then
  pass "a missing container keeps the window"
else
  fail "a missing container keeps the window"
fi

# gap_note <window record>: the replacement text for that recorded boundary.
gap_note() {
  printf "so the previous container's log after %s may not have been collected" \
    "$(date -u -d "@$(($(cut -d' ' -f2 <<<"$1") / 1000000000))" +%FT%TZ)"
}

# replace_container [docker run options...]: remove the current container and
# start a new one under the same name, as Compose and Kamal do on a deploy.
replace_container() {
  docker rm -f -v "${container_ids[${#container_ids[@]} - 1]}" >/dev/null
  start_container "$@"
}

# A replacement is read from the new container's start and sent as an
# app-container warning naming the possible gap; the next run returns to ok.
window_before=$(cat "$ERROR_WATCH_STATE_DIR/app-errors.window")
replace_container
raise_request_exception 1
run_watch
expect_run "after a replacement the gap and the new container's error are sent" 0 \
  "[app-container] WARNING,[app-errors] WARNING,[job-failures] OK"
expect_text "the replacement run counts the new container's error from its start" app-errors \
  "1 app_error line(s) in the container log: ActiveRecord::StatementInvalid (application.action_dispatch) x1"
expect_text "the replacement warning names the possible gap" app-container "$(gap_note "$window_before")"
if [ "$(window_id)" = "${container_ids[1]}" ]; then
  pass "the window records the new container ID"
else
  fail "the window records the new container ID: $(cat "$ERROR_WATCH_STATE_DIR/app-errors.window")"
fi
run_watch
expect_run "the next run on the new container returns app-container to ok and counts nothing again" 0 \
  "[app-container] OK,[app-errors] OK"

# A replacement without errors in the new container still sends the warning.
window_before=$(cat "$ERROR_WATCH_STATE_DIR/app-errors.window")
replace_container
run_watch
expect_run "a replacement without errors is sent as an app-container warning" 0 "[app-container] WARNING"
expect_text "the error-free replacement warning names the possible gap" app-container "$(gap_note "$window_before")"
# Replaced again before any ok run: the second replacement is sent as well.
window_before=$(cat "$ERROR_WATCH_STATE_DIR/app-errors.window")
replace_container
run_watch
expect_run "a second replacement right after a replacement warning is sent again" 0 "[app-container] WARNING"
expect_text "the second warning names the new container and its own gap" app-container \
  "container replaced (now ${container_ids[${#container_ids[@]} - 1]:0:12}), $(gap_note "$window_before")"
run_watch
expect_run "the run after the replacements returns to ok" 0 "[app-container] OK"

# A replacement whose log cannot be read (logging driver none) keeps failing
# after its warning was sent: the warning comes once, not on every run.
window_before=$(cat "$ERROR_WATCH_STATE_DIR/app-errors.window")
replace_container --log-driver none
run_watch
expect_run "a replacement with an unreadable log sends its warning and exits non-zero" 1 "[app-container] WARNING"
run_watch
expect_run "the next failing run does not repeat the warning" 1 ""
run_watch
expect_run "nor does the one after it" 1 ""
replace_container
run_watch
expect_run "a further replacement with a readable log is warned about again" 0 "[app-container] WARNING"
expect_text "that warning names the gap since the last recorded window" app-container "$(gap_note "$window_before")"
run_watch
expect_run "the run after it returns app-container to ok" 0 "[app-container] OK"

# A replacement while app-errors is already warning still sends the
# replacement warning; a failed send of it keeps the old ID, so the next run
# sends it again.
raise_request_exception 1
run_watch
expect_run "an error before the next replacement makes app-errors warning" 0 "[app-errors] WARNING"
window_before=$(cat "$ERROR_WATCH_STATE_DIR/app-errors.window")
replace_container
raise_request_exception 1
printf '%s\n' "${hook_url%/hook}/fail" >"$NOTIFY_WEBHOOK_FILE"
run_watch
expect_run "a failed replacement warning send exits non-zero" 1 ""
if [ "$(cat "$ERROR_WATCH_STATE_DIR/app-errors.window")" = "$window_before" ]; then
  pass "a failed replacement warning send keeps the old container ID"
else
  fail "a failed replacement warning send keeps the old container ID"
fi
printf '%s\n' "$hook_url" >"$NOTIFY_WEBHOOK_FILE"
run_watch
expect_run "the replacement warning arrives while app-errors stays warning" 0 "[app-container] WARNING"
expect_text "that warning names the possible gap" app-container "$(gap_note "$window_before")"
run_watch
expect_run "the run after it returns app-container to ok" 0 "[app-container] OK,[app-errors] OK"

status=0
"$watch" >/dev/null 2>&1 || status=$?
if [ "$status" -eq 2 ]; then
  pass "no container argument exits 2"
else
  fail "no container argument exits 2 (got $status)"
fi

# A run whose names already exist stops without touching them. Here the
# names of a second run are taken in advance (owned by this run).
child_id=$run_id-child
child_tag=lite-docker-registry-error-watch-test:$child_id-bystander
child_container=lite-docker-registry-error-watch-test-$child_id-bystander
docker tag "$image" "$child_tag"
own_tags+=("$child_tag")
container_ids+=("$(docker create --name "$child_container" "$child_tag")")
status=0
ERROR_WATCH_TEST_RUN_ID=$child_id "$here/error_watch_test.sh" >"$work/child" 2>&1 || status=$?
if [ "$status" -eq 1 ] && grep -q 'already exists' "$work/child" &&
  docker image inspect "$child_tag" >/dev/null 2>&1 &&
  docker container inspect "$child_container" >/dev/null 2>&1; then
  pass "a run over an existing tag stops and leaves the tag and container"
else
  fail "a run over an existing tag stops and leaves the tag and container (exit $status: $(cat "$work/child"))"
fi
docker rmi "$child_tag" >/dev/null
status=0
ERROR_WATCH_TEST_RUN_ID=$child_id "$here/error_watch_test.sh" >"$work/child" 2>&1 || status=$?
if [ "$status" -eq 1 ] && grep -q "container $child_container already exists" "$work/child" &&
  docker container inspect "$child_container" >/dev/null 2>&1; then
  pass "a run over an existing container stops and leaves the container"
else
  fail "a run over an existing container stops and leaves the container (exit $status: $(cat "$work/child"))"
fi

# Cleanup removes only what this run created: a tag and a container it did
# not create (here made for the check) stay.
docker tag "$image" "$bystander_tag"
bystander_tag_made=1
bystander_id=$(docker create --name "$bystander" "$bystander_tag")
removed_ids=("${container_ids[@]}")
cleanup_run
left=0
for id in "${removed_ids[@]}"; do
  docker container inspect "$id" >/dev/null 2>&1 && left=1
done
docker image inspect "$image" >/dev/null 2>&1 && left=1
if [ "$left" -eq 0 ] && docker image inspect "$bystander_tag" >/dev/null 2>&1 &&
  docker container inspect "$bystander" >/dev/null 2>&1; then
  pass "cleanup removes this run's containers and tag and keeps others"
else
  fail "cleanup removes this run's containers and tag and keeps others (own left: $left)"
fi

if [ "$failures" -ne 0 ]; then
  printf '%d check(s) failed\n' "$failures"
  exit 1
fi
printf 'all checks passed\n'
