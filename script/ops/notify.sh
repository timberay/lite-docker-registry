#!/usr/bin/env bash
# Send an alert for one host check to the operator's messenger webhook (OPS-05).
#
# Usage: notify.sh <check> <state> <message>
#   check    check name, letters/digits/_/- only (e.g. backup, disk, backup-age, errors)
#   state    ok | warning | critical
#   message  text shown in the alert
# Callers (backup, disk/backup-age and error monitors) run this on every check
# and let it decide whether to send.
#
# Sends only when <state> differs from the last state sent for <check>; while
# the state stays the same it re-sends at most once every 24 hours. The state
# is recorded only after a successful send, so a failed send is retried on the
# next run. Body is {"text": "[<check>] <STATE>: <message>"} (Slack, Google Chat).
#
# Environment (defaults are the host paths):
#   NOTIFY_WEBHOOK_FILE  webhook URL file, root-only (default /etc/lite-docker-registry/webhook-url)
#   NOTIFY_STATE_DIR     last-sent state per check (default /var/lib/lite-docker-registry/notify)
#
# Exit status: 0 sent or not needed; 1 send failed; 2 usage error or missing/empty URL file.
set -euo pipefail

webhook_file=${NOTIFY_WEBHOOK_FILE:-/etc/lite-docker-registry/webhook-url}
state_dir=${NOTIFY_STATE_DIR:-/var/lib/lite-docker-registry/notify}
resend_after=86400

usage() {
  echo "usage: notify.sh <check> <ok|warning|critical> <message>" >&2
  exit 2
}

[ "$#" -eq 3 ] || usage
check=$1 state=$2 message=$3
[[ "$check" =~ ^[A-Za-z0-9_-]+$ ]] || usage
case "$state" in ok | warning | critical) ;; *) usage ;; esac

state_file="$state_dir/$check.state"
now=$(date +%s)

last_state="" last_sent=0
if [ -r "$state_file" ]; then
  read -r last_state last_sent <"$state_file" || true
fi
if [ "$state" = "$last_state" ] && [ $((now - ${last_sent:-0})) -lt "$resend_after" ]; then
  exit 0
fi

if [ ! -r "$webhook_file" ]; then
  echo "notify.sh: webhook URL file not readable: $webhook_file" >&2
  exit 2
fi
url=$(head -n 1 "$webhook_file" | tr -d '[:space:]')
if [ -z "$url" ]; then
  echo "notify.sh: webhook URL file is empty: $webhook_file" >&2
  exit 2
fi

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '%s' "$s"
}
text="[$check] ${state^^}: $message"
body=$(printf '{"text":"%s"}' "$(json_escape "$text")")

# The URL goes to curl through a config file descriptor, not argv, so it does
# not show up in the process list.
if ! curl -sS -f --max-time 10 -H 'Content-Type: application/json' \
  --data-binary @- -K <(printf 'url = "%s"\n' "$url") -o /dev/null <<<"$body"; then
  echo "notify.sh: sending $check $state failed" >&2
  exit 1
fi

umask 077
mkdir -p "$state_dir"
printf '%s %s\n' "$state" "$now" >"$state_file.tmp"
mv "$state_file.tmp" "$state_file"
