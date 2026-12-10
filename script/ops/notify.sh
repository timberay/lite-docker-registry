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
# Needs bash, curl, flock (util-linux) and python3 (JSON encoding).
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

# Check the URL file before deciding to skip, so a lost file is reported on
# every run, not only when a message is due.
if [ ! -r "$webhook_file" ]; then
  echo "notify.sh: webhook URL file not readable: $webhook_file" >&2
  exit 2
fi
url=$(head -n 1 "$webhook_file" | tr -d '[:space:]')
if [ -z "$url" ]; then
  echo "notify.sh: webhook URL file is empty: $webhook_file" >&2
  exit 2
fi

umask 077
mkdir -p "$state_dir"
state_file="$state_dir/$check.state"

# Hold a per-check lock from reading the last state until the new one is
# recorded, so concurrent runs of one check send at most once.
exec 9>"$state_dir/$check.lock"
flock 9

now=$(date +%s)
last_state="" last_sent=0
if [ -r "$state_file" ]; then
  read -r last_state last_sent <"$state_file" || true
fi
if [ "$state" = "$last_state" ] && [ $((now - ${last_sent:-0})) -lt "$resend_after" ]; then
  exit 0
fi

text="[$check] ${state^^}: $message"
body=$(printf '%s' "$text" | python3 -I -c '
import json, sys
sys.stdout.write(json.dumps({"text": sys.stdin.buffer.read().decode("utf-8", "replace")}))
')

# The URL goes to curl through a config file descriptor, not argv, so it does
# not show up in the process list; \ and " are escaped for the quoted config
# value, and --globoff keeps [ ] { } literal. Only a 2xx answer counts as
# delivered; curl does not follow redirects here, so a 3xx means nothing was
# received.
config_url=${url//\\/\\\\}
config_url=${config_url//\"/\\\"}
if ! code=$(curl -sS --globoff --max-time 10 -H 'Content-Type: application/json' \
  --data-binary @- -K <(printf 'url = "%s"\n' "$config_url") -o /dev/null \
  -w '%{http_code}' <<<"$body"); then
  echo "notify.sh: sending $check $state failed" >&2
  exit 1
fi
case "$code" in
2??) ;;
*)
  echo "notify.sh: sending $check $state failed: HTTP $code" >&2
  exit 1
  ;;
esac

tmp=$(mktemp "$state_file.XXXXXX")
printf '%s %s\n' "$state" "$now" >"$tmp"
mv "$tmp" "$state_file"
