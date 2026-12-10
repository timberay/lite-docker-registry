#!/usr/bin/env bash
# Automated check for script/ops/notify.sh against a local fake webhook receiver.
# Needs bash, curl and python3; no root, no network beyond 127.0.0.1.
# Usage: script/ops/notify_test.sh   (exit 0 = all checks passed)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
notify="$here/notify.sh"
work=$(mktemp -d)
receiver_pid=""

cleanup() {
  if [ -n "$receiver_pid" ]; then
    kill "$receiver_pid" 2>/dev/null || true
    wait "$receiver_pid" 2>/dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

python3 "$here/fake_webhook_receiver.py" "$work/port" "$work/received" &
receiver_pid=$!
for _ in $(seq 50); do
  [ -s "$work/port" ] && break
  sleep 0.1
done
port=$(cat "$work/port")
touch "$work/received"

export NOTIFY_WEBHOOK_FILE="$work/webhook-url"
export NOTIFY_STATE_DIR="$work/state"
printf 'http://127.0.0.1:%s/hook\n' "$port" >"$NOTIFY_WEBHOOK_FILE"

failures=0
pass() { printf 'ok   - %s\n' "$1"; }
fail() {
  printf 'FAIL - %s\n' "$1"
  failures=$((failures + 1))
}

received() { wc -l <"$work/received" | tr -d ' '; }

# run_expect <description> <expected exit: 0|nonzero> <expected received count> <notify args...>
run_expect() {
  local desc=$1 want_exit=$2 want_count=$3 status=0
  shift 3
  "$notify" "$@" >/dev/null 2>"$work/stderr" || status=$?
  local got_count
  got_count=$(received)
  if { [ "$want_exit" = 0 ] && [ "$status" -eq 0 ]; } ||
    { [ "$want_exit" = nonzero ] && [ "$status" -ne 0 ]; }; then
    if [ "$got_count" -eq "$want_count" ]; then
      pass "$desc (exit $status, received $got_count)"
      return
    fi
  fi
  fail "$desc (exit $status, want $want_exit; received $got_count, want $want_count)"
  sed 's/^/       /' "$work/stderr"
}

# set_sent_ago <check> <state> <seconds>: pretend <state> was last sent <seconds> ago.
set_sent_ago() {
  printf '%s %s\n' "$2" "$(($(date +%s) - $3))" >"$NOTIFY_STATE_DIR/$1.state"
}

# Transitions: ok -> warning -> critical -> ok, one message each (first run has no record).
run_expect "first ok sends" 0 1 backup ok "backup finished"
run_expect "same ok again sends nothing" 0 1 backup ok "backup finished"

# A missing URL file fails even when nothing would be sent.
mv "$NOTIFY_WEBHOOK_FILE" "$work/webhook-url.saved"
run_expect "missing URL file fails while the state is unchanged" nonzero 1 backup ok "backup finished"
mv "$work/webhook-url.saved" "$NOTIFY_WEBHOOK_FILE"
run_expect "ok -> warning sends" 0 2 backup warning "backup slow"
run_expect "same warning again sends nothing" 0 2 backup warning "backup slow"
run_expect "warning -> critical sends" 0 3 backup critical "backup failed"
run_expect "same critical again sends nothing" 0 3 backup critical "backup failed"

# Daily re-send, with the recorded send time moved back.
set_sent_ago backup critical $((23 * 3600))
run_expect "same critical 23h later sends nothing" 0 3 backup critical "backup failed"
set_sent_ago backup critical $((25 * 3600))
run_expect "same critical 25h later re-sends" 0 4 backup critical "backup failed"
run_expect "same critical right after re-send sends nothing" 0 4 backup critical "backup failed"

run_expect "critical -> ok sends" 0 5 backup ok "backup finished"

# Each check keeps its own state.
run_expect "another check sends its own first state" 0 6 disk ok "disk 40% used"

# Message is valid JSON carrying the check, state and the message text unchanged,
# including every kind of control character.
msg=$'quote " backslash \\ tab \t newline\nCR \r BS \b FF \f SOH \x01 US \x1f DEL \x7f end'
run_expect "message with special characters sends" 0 7 escape warning "$msg"
if tail -n 1 "$work/received" | python3 -c '
import json, sys
text = json.load(sys.stdin)["text"]
sys.exit(0 if text == "[escape] WARNING: " + sys.argv[1] else 1)
' "$msg"; then
  pass "body is JSON with check, state and exact message"
else
  fail "body is JSON with check, state and exact message: $(tail -n 1 "$work/received")"
fi

# Concurrent runs of one check send once.
pids=()
for _ in $(seq 10); do
  "$notify" concurrent critical "same time" 2>/dev/null &
  pids+=("$!")
done
wait_status=0
for pid in "${pids[@]}"; do
  wait "$pid" || wait_status=1
done
if [ "$wait_status" -eq 0 ] && [ "$(received)" -eq 8 ] &&
  [ "$(cut -d' ' -f1 <"$NOTIFY_STATE_DIR/concurrent.state")" = critical ] &&
  [ -z "$(find "$NOTIFY_STATE_DIR" -name 'concurrent.state.*')" ]; then
  pass "10 concurrent runs of one check send once (received $(received))"
else
  fail "10 concurrent runs of one check send once (status $wait_status, received $(received), want 8)"
fi

# Errors exit non-zero and do not record the state.
mv "$NOTIFY_WEBHOOK_FILE" "$work/webhook-url.saved"
run_expect "missing URL file exits non-zero" nonzero 8 urlcheck warning "x"
: >"$NOTIFY_WEBHOOK_FILE"
run_expect "empty URL file exits non-zero" nonzero 8 urlcheck warning "x"

printf 'http://127.0.0.1:%s/fail\n' "$port" >"$NOTIFY_WEBHOOK_FILE"
run_expect "HTTP 500 from receiver exits non-zero" nonzero 8 urlcheck warning "x"
printf 'http://127.0.0.1:%s/redirect\n' "$port" >"$NOTIFY_WEBHOOK_FILE"
run_expect "HTTP 302 from receiver exits non-zero" nonzero 8 urlcheck warning "x"

kill "$receiver_pid"
wait "$receiver_pid" 2>/dev/null || true
receiver_pid=""
printf 'http://127.0.0.1:%s/hook\n' "$port" >"$NOTIFY_WEBHOOK_FILE"
run_expect "unreachable receiver exits non-zero" nonzero 8 urlcheck warning "x"
if [ -e "$NOTIFY_STATE_DIR/urlcheck.state" ]; then
  fail "failed sends recorded no state"
else
  pass "failed sends recorded no state"
fi

python3 "$here/fake_webhook_receiver.py" "$work/port2" "$work/received" &
receiver_pid=$!
for _ in $(seq 50); do
  [ -s "$work/port2" ] && break
  sleep 0.1
done
printf 'http://127.0.0.1:%s/hook\n' "$(cat "$work/port2")" >"$NOTIFY_WEBHOOK_FILE"
run_expect "after a failed send the same state is retried" 0 9 urlcheck warning "x"

# The URL is sent exactly as written: no curl globbing of [ ] { }, a " kept,
# and the URL (a secret) never printed.
port2=$(cat "$work/port2")
path='/hook?x=[1-3]&y={a,b}&q="z"&k=SECRETKEY'
printf 'http://127.0.0.1:%s%s\n' "$port2" "$path" >"$NOTIFY_WEBHOOK_FILE"
run_expect "URL with [ ] { } \" sends once" 0 10 urlchars ok "x"
if [ "$(tail -n 1 "$work/received.paths")" = "$path" ] && ! grep -q SECRETKEY "$work/stderr"; then
  pass "URL with [ ] { } \" arrives unchanged, not printed"
else
  fail "URL with [ ] { } \" arrives unchanged, not printed: $(tail -n 1 "$work/received.paths")"
fi
printf 'http://127.0.0.1:%s/hook?x=[abc&k=SECRETKEY\n' "$port2" >"$NOTIFY_WEBHOOK_FILE"
run_expect "URL with an unclosed [ sends once" 0 11 urlbracket ok "x"
if [ "$(tail -n 1 "$work/received.paths")" = "/hook?x=[abc&k=SECRETKEY" ] && ! grep -q SECRETKEY "$work/stderr"; then
  pass "URL with an unclosed [ arrives unchanged, not printed"
else
  fail "URL with an unclosed [ arrives unchanged, not printed: $(tail -n 1 "$work/received.paths")"
fi

# Usage errors.
run_expect "unknown state exits non-zero" nonzero 11 backup broken "x"
run_expect "check name with a slash exits non-zero" nonzero 11 ../backup ok "x"
run_expect "missing message exits non-zero" nonzero 11 backup ok

if [ "$failures" -ne 0 ]; then
  printf '%d check(s) failed\n' "$failures"
  exit 1
fi
printf 'all checks passed\n'
