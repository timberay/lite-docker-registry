#!/usr/bin/env bash
# Automated check for script/ops/backup.sh (OPS-05 L2) on local resources only:
# an app container from docker-compose.yml (a Compose project named
# ldr-backup-test-<random> per run, storage on a temporary bind mount instead of
# the named volume, no .env), a local restic REST server in --append-only mode
# (container ldr-backup-test-<random>-rest), and the local fake webhook receiver.
# Needs docker (Compose 2.24 or later), restic, sqlite3, python3, curl and flock.
# All runs share one lock file in the test's temporary folder; /run/lock is not
# touched, and backup.sh's default lock path is only checked as text. Removes
# only the containers, networks, volumes, built image and temporary files this
# run made.
# Usage: script/ops/backup_test.sh   (exit 0 = all checks passed)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
backup="$here/backup.sh"
run_id=$(python3 -I -c 'import secrets; print(secrets.token_hex(4))')
project=ldr-backup-test-$run_id
rest_name=$project-rest
rest_image=restic/rest-server:0.14.0
work=$(mktemp -d)
receiver_pid="" rest_id="" compose_started="" other_id=""

compose() {
  REGISTRY_HOST=localhost docker compose -p "$project" \
    -f "$root/docker-compose.yml" -f "$work/compose.override.yml" "$@"
}

cleanup() {
  if [ -n "$receiver_pid" ]; then
    kill "$receiver_pid" 2>/dev/null || true
    wait "$receiver_pid" 2>/dev/null || true
  fi
  if [ -n "$other_id" ]; then
    docker rm -f "$other_id" >/dev/null 2>&1 || true
  fi
  if [ -n "$compose_started" ]; then
    compose down -v --rmi local --remove-orphans >/dev/null 2>&1 || true
  fi
  if [ -n "$rest_id" ]; then
    docker rm -f "$rest_id" >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

failures=0
pass() { printf 'ok   - %s\n' "$1"; }
fail() {
  printf 'FAIL - %s\n' "$1"
  failures=$((failures + 1))
}

# --- Fake webhook receiver (L1) ---
python3 "$here/fake_webhook_receiver.py" "$work/port" "$work/received" &
receiver_pid=$!
for _ in $(seq 50); do
  [ -s "$work/port" ] && break
  sleep 0.1
done
touch "$work/received"
export NOTIFY_WEBHOOK_FILE="$work/webhook-url"
export NOTIFY_STATE_DIR="$work/notify-state"
printf 'http://127.0.0.1:%s/hook\n' "$(cat "$work/port")" >"$NOTIFY_WEBHOOK_FILE"

# --- Local restic REST server, append-only, and the repository ---
mkdir -p "$work/rest-data"
rest_id=$(docker run -d --name "$rest_name" --user "$(id -u):$(id -g)" \
  -e DISABLE_AUTHENTICATION=1 -e OPTIONS=--append-only \
  -v "$work/rest-data:/data" -p 127.0.0.1::8000 "$rest_image")
rest_port=$(docker port "$rest_id" 8000/tcp | head -n 1 | sed 's/.*://')
python3 -I -c 'import secrets; print(secrets.token_hex(32))' >"$work/restic-password"
export RESTIC_REPOSITORY="rest:http://127.0.0.1:$rest_port/"
export RESTIC_PASSWORD_FILE="$work/restic-password"
export RESTIC_CACHE_DIR="$work/restic-cache"
for _ in $(seq 50); do
  restic init -q >/dev/null 2>&1 && break
  sleep 0.2
done
restic cat config >/dev/null

# --- App container from docker-compose.yml with storage on a bind mount ---
mkdir -p "$work/storage"
cat >"$work/compose.override.yml" <<EOF
services:
  app:
    env_file: !reset []
    environment:
      SECRET_KEY_BASE: $(python3 -I -c 'import secrets; print(secrets.token_hex(64))')
      REGISTRY_HOST: localhost
    volumes: !override
      - $work/storage:/rails/storage
EOF
compose_started=1
compose up -d --build --wait app >/dev/null 2>&1
container=$(compose ps -q app)
# A second container on the same storage, as during a deploy's container swap.
other_name=$project-other
other_id=$(docker run -d --name "$other_name" --entrypoint sleep \
  -v "$work/storage:/rails/storage" "$(docker inspect -f '{{.Image}}' "$container")" infinity)

export BACKUP_EXCEPTIONS_FILE="$work/malformed-refs"
mkdir -p "$work/backup-state"
export BACKUP_LAST_SUCCESS_FILE="$work/backup-state/backup-last-success"

# Seed one image: config + 2 layers, each blob file stored through BlobStore,
# plus a pending *.tmp file and an upload session that must stay out of the backup.
docker exec "$container" bin/rails runner '
  store = BlobStore.new
  user = User.create!(email: "backup-test@example.com")
  identity = Identity.create!(user: user, provider: "google_oauth2", uid: "backup-test", email: user.email)
  repo = Repository.create!(name: "backup-test", owner_identity: identity)
  config, *layers = %w[config layer1 layer2].map do |content|
    digest = "sha256:#{Digest::SHA256.hexdigest(content)}"
    store.put(digest, StringIO.new(content))
    Blob.create!(digest: digest, size: content.bytesize)
  end
  manifest = repo.manifests.create!(digest: "sha256:#{Digest::SHA256.hexdigest("m1")}",
    media_type: "application/vnd.oci.image.manifest.v1+json", payload: "{}", size: 2,
    config_digest: config.digest)
  layers.each_with_index { |blob, i| manifest.layers.create!(blob: blob, position: i) }
  File.write(store.path_for(config.digest) + ".0123456789abcdef.tmp", "pending")
  store.create_upload("upload-in-progress")
' >/dev/null
blobs="$work/storage/registry/blobs"
layer1_hex=$(printf 'layer1' | sha256sum | cut -d' ' -f1)
layer1_path="$blobs/sha256/${layer1_hex:0:2}/$layer1_hex"
m2_digest="sha256:$(printf 'm2' | sha256sum | cut -d' ' -f1)"

# Every run below shares this lock, as runs on one host share the default.
export BACKUP_LOCK_FILE="$work/backup.lock"
# The default lock is one fixed path per host, whatever the container.
# shellcheck disable=SC2016 # the line is matched literally
if grep -qxF 'lock_file=${BACKUP_LOCK_FILE:-/run/lock/lite-docker-registry-backup.lock}' "$backup"; then
  pass "default lock is /run/lock/lite-docker-registry-backup.lock"
else
  fail "default lock is /run/lock/lite-docker-registry-backup.lock"
fi

received() { wc -l <"$work/received" | tr -d ' '; }
last_success() { cat "$BACKUP_LAST_SUCCESS_FILE" 2>/dev/null || true; }

# run_backup <description> <expected exit: 0|nonzero> [PATH prefix]
# Checks the exit status, that exactly one alert arrived with the expected
# state, that the success record moved only on success and that the staging
# folder is gone. Each run starts from an empty alert state so every failure
# must alert on its own.
run_backup() {
  local desc=$1 want=$2 path_prefix=${3:-} status=0 before_count before_success
  rm -rf "$NOTIFY_STATE_DIR"
  before_count=$(received)
  before_success=$(last_success)
  PATH="${path_prefix:+$path_prefix:}$PATH" "$backup" "$container" >"$work/out" 2>&1 || status=$?
  local count want_state alert
  count=$(received)
  alert=$(tail -n 1 "$work/received")
  if [ "$want" = 0 ]; then want_state=OK; else want_state=CRITICAL; fi
  if { [ "$want" = 0 ] && [ "$status" -eq 0 ]; } || { [ "$want" = nonzero ] && [ "$status" -ne 0 ]; }; then
    pass "$desc (exit $status)"
  else
    fail "$desc (exit $status, want $want)"
    sed 's/^/       /' "$work/out"
  fi
  if [ "$count" -eq $((before_count + 1)) ] && [[ "$alert" == *"[backup] $want_state:"* ]]; then
    pass "$desc: one $want_state alert arrived"
  else
    fail "$desc: one $want_state alert arrived (received $((count - before_count)), last: $alert)"
  fi
  if [ "$want" = 0 ]; then
    if [[ "$(last_success)" =~ ^[0-9]+$ ]] && [ "$(last_success)" != "$before_success" ] &&
      [ $(($(date +%s) - $(last_success))) -lt 600 ]; then
      pass "$desc: success time recorded as epoch seconds"
    else
      fail "$desc: success time recorded as epoch seconds (got '$(last_success)')"
    fi
  elif [ "$(last_success)" = "$before_success" ]; then
    pass "$desc: success time unchanged"
  else
    fail "$desc: success time unchanged (was '$before_success', now '$(last_success)')"
  fi
  if [ -e "$work/storage/backup-staging" ]; then
    fail "$desc: staging folder removed"
  else
    pass "$desc: staging folder removed"
  fi
}

# 1. Normal backup: the stage 2 gate items.
run_backup "backup of a consistent registry succeeds" 0
restic ls --json latest >"$work/ls.json" || true
if python3 -I - "$work/ls.json" <<'PY'; then
import json, sys
files = set()
for line in open(sys.argv[1]):
    node = json.loads(line)
    if node.get("struct_type") == "node" and node["type"] == "file":
        files.add(node["path"])
dbs = {f"/backup-staging/{n}.sqlite3" for n in
       ("production", "production_cache", "production_queue", "production_cable")}
blobs = {p for p in files if p.startswith("/registry/blobs/")}
ok = (dbs <= files and len(blobs) == 3
      and not any(p.endswith(".tmp") or p.startswith("/registry/uploads") for p in files)
      and not any(p.startswith("/backup-staging/") and p not in dbs for p in files))
sys.exit(0 if ok else 1)
PY
  pass "snapshot holds the 4 DB copies and 3 blobs, no *.tmp, no uploads"
else
  fail "snapshot holds the 4 DB copies and 3 blobs, no *.tmp, no uploads"
  cat "$work/ls.json"
fi
integrity=""
for db in production production_cache production_queue production_cable; do
  restic dump latest "/backup-staging/$db.sqlite3" >"$work/$db.sqlite3" || true
  integrity+="$(sqlite3 "$work/$db.sqlite3" 'PRAGMA integrity_check') "
done
if [ "$integrity" = "ok ok ok ok " ]; then
  pass "the 4 DB copies restored from the snapshot pass integrity_check"
else
  fail "the 4 DB copies restored from the snapshot pass integrity_check ($integrity)"
fi
if restic check >"$work/check.out" 2>&1; then
  pass "restic check passes"
else
  fail "restic check passes"
  sed 's/^/       /' "$work/check.out"
fi

# 2. One referenced blob missing.
mv "$layer1_path" "$work/layer1.saved"
run_backup "backup with one referenced blob removed fails" nonzero
if grep -q "sha256:$layer1_hex" "$work/out"; then
  pass "missing blob digest is reported"
else
  fail "missing blob digest is reported"
fi
mv "$work/layer1.saved" "$layer1_path"

# 3. A malformed reference that the list does not hold (the list holds the same
# reference for another manifest).
docker exec "$container" bin/rails runner '
  repo = Repository.find_by!(name: "backup-test")
  repo.manifests.create!(digest: ARGV[0], media_type: "application/vnd.oci.image.manifest.v1+json",
    payload: "{}", size: 2, config_digest: "sha256:../../not-a-digest")
' "$m2_digest" >/dev/null
python3 -I -c '
import json, sys
print(json.dumps({"repository": "backup-test", "manifest": sys.argv[1], "reference": "sha256:../../not-a-digest"}))
' "sha256:$(printf 'm1' | sha256sum | cut -d' ' -f1)" >"$BACKUP_EXCEPTIONS_FILE"
run_backup "malformed reference not in the list fails" nonzero
if grep -q "$m2_digest" "$work/out"; then
  pass "malformed reference is reported with its manifest"
else
  fail "malformed reference is reported with its manifest"
fi

# 4. The list holds exactly the malformed reference.
python3 -I -c '
import json, sys
print(json.dumps({"repository": "backup-test", "manifest": sys.argv[1], "reference": "sha256:../../not-a-digest"}))
' "$m2_digest" >"$BACKUP_EXCEPTIONS_FILE"
run_backup "only the listed malformed reference passes" 0

# 5. Reading the snapshot's file list fails.
mkdir -p "$work/shim"
real_restic=$(command -v restic)
cat >"$work/shim/restic" <<EOF
#!/usr/bin/env bash
if [ "\$1" = ls ]; then
  echo "restic ls: simulated failure" >&2
  exit 1
fi
exec "$real_restic" "\$@"
EOF
chmod +x "$work/shim/restic"
run_backup "failing restic ls fails" nonzero "$work/shim"

# 6. restic ls succeeds but its listing is empty, or lacks one DB copy.
mkdir -p "$work/shim-empty" "$work/shim-nodb"
cat >"$work/shim-empty/restic" <<EOF
#!/usr/bin/env bash
if [ "\$1" = ls ]; then exit 0; fi
exec "$real_restic" "\$@"
EOF
cat >"$work/shim-nodb/restic" <<EOF
#!/usr/bin/env bash
set -o pipefail
if [ "\$1" = ls ]; then
  "$real_restic" "\$@" | grep -v '"path":"/backup-staging/production.sqlite3"'
  exit
fi
exec "$real_restic" "\$@"
EOF
chmod +x "$work/shim-empty/restic" "$work/shim-nodb/restic"
run_backup "empty restic ls listing fails" nonzero "$work/shim-empty"
if grep -q "snapshot listing is incomplete" "$work/out"; then
  pass "empty listing is reported as incomplete, not as missing blobs"
else
  fail "empty listing is reported as incomplete, not as missing blobs"
fi
run_backup "restic ls listing without the main DB copy fails" nonzero "$work/shim-nodb"
if grep -q "no /backup-staging/production.sqlite3" "$work/out"; then
  pass "listing without the main DB copy is reported"
else
  fail "listing without the main DB copy is reported"
fi

# 7. A second run while one is in progress fails with an alert and leaves the
# running one's staging folder alone; the running one still succeeds. A third
# run given the other container on the same storage, recording its success
# time elsewhere, is blocked the same way.
mkdir -p "$work/shim-slow"
cat >"$work/shim-slow/restic" <<EOF
#!/usr/bin/env bash
if [ "\$1" = backup ]; then
  touch "$work/slow-started"
  sleep 5
fi
exec "$real_restic" "\$@"
EOF
chmod +x "$work/shim-slow/restic"
rm -rf "$NOTIFY_STATE_DIR"
before_count=$(received)
before_success=$(last_success)
PATH="$work/shim-slow:$PATH" "$backup" "$container" >"$work/out.first" 2>&1 &
first_pid=$!
for _ in $(seq 100); do
  [ -e "$work/slow-started" ] && break
  sleep 0.1
done
second_status=0
"$backup" "$container" >"$work/out" 2>&1 || second_status=$?
second_alert=$(tail -n 1 "$work/received")
second_count=$(received)
rm -rf "$NOTIFY_STATE_DIR"
third_status=0
BACKUP_LAST_SUCCESS_FILE="$work/other-state/backup-last-success" \
  "$backup" "$other_name" >"$work/out.third" 2>&1 || third_status=$?
third_alert=$(tail -n 1 "$work/received")
third_count=$(received)
staging_kept=no
if [ -e "$work/storage/backup-staging/production.sqlite3" ]; then staging_kept=yes; fi
first_status=0
wait "$first_pid" || first_status=$?
if [ "$second_status" -eq 1 ] && grep -q "another backup run is still in progress" "$work/out" &&
  [ "$second_count" -eq $((before_count + 1)) ] && [[ "$second_alert" == *"[backup] CRITICAL:"* ]]; then
  pass "second concurrent run fails with one CRITICAL alert"
else
  fail "second concurrent run fails with one CRITICAL alert (exit $second_status, alert: $second_alert)"
  sed 's/^/       /' "$work/out"
fi
if [ "$third_status" -eq 1 ] && grep -q "another backup run is still in progress" "$work/out.third" &&
  [ "$third_count" -eq $((before_count + 2)) ] && [[ "$third_alert" == *"[backup] CRITICAL:"* ]] &&
  [ ! -e "$work/other-state/backup-last-success" ]; then
  pass "concurrent run on another container of the same storage fails with one CRITICAL alert"
else
  fail "concurrent run on another container of the same storage fails with one CRITICAL alert (exit $third_status, alert: $third_alert)"
  sed 's/^/       /' "$work/out.third"
fi
if [ "$staging_kept" = yes ]; then
  pass "blocked concurrent runs leave the running staging folder"
else
  fail "blocked concurrent runs leave the running staging folder"
fi
if [ "$first_status" -eq 0 ] && [ "$(received)" -eq $((before_count + 3)) ] &&
  [[ "$(tail -n 1 "$work/received")" == *"[backup] OK:"* ]] &&
  [ "$(last_success)" != "$before_success" ]; then
  pass "first concurrent run still succeeds"
else
  fail "first concurrent run still succeeds (exit $first_status)"
  sed 's/^/       /' "$work/out.first"
fi

# 8. The success time cannot be written (its parent is a regular file, which
# also stops root): failure, alert, the recorded time kept.
saved_success=$(last_success)
: >"$work/not-a-folder"
BACKUP_LAST_SUCCESS_FILE="$work/not-a-folder/backup-last-success" \
  run_backup "success time that cannot be written fails" nonzero
if [ -n "$saved_success" ] && [ "$(last_success)" = "$saved_success" ]; then
  pass "success time write failure keeps the recorded time"
else
  fail "success time write failure keeps the recorded time (was '$saved_success', now '$(last_success)')"
fi
if grep -q "writing the success time failed" "$work/out"; then
  pass "success time write failure is reported"
else
  fail "success time write failure is reported"
fi

# 9. The ok notice cannot be sent: the backup still counts as successful.
good_url=$(cat "$NOTIFY_WEBHOOK_FILE")
printf 'http://127.0.0.1:%s/fail\n' "$(cat "$work/port")" >"$NOTIFY_WEBHOOK_FILE"
rm -rf "$NOTIFY_STATE_DIR"
before_count=$(received)
before_success=$(last_success)
status=0
"$backup" "$container" >"$work/out" 2>&1 || status=$?
printf '%s\n' "$good_url" >"$NOTIFY_WEBHOOK_FILE"
if [ "$status" -eq 0 ] && [ "$(received)" -eq "$before_count" ] &&
  [ "$(last_success)" != "$before_success" ] && grep -q "sending the ok notice failed" "$work/out"; then
  pass "failed ok notice keeps exit 0 and the new success time"
else
  fail "failed ok notice keeps exit 0 and the new success time (exit $status, success '$(last_success)')"
  sed 's/^/       /' "$work/out"
fi

if [ "$failures" -ne 0 ]; then
  printf '%d check(s) failed\n' "$failures"
  exit 1
fi
printf 'all checks passed\n'
