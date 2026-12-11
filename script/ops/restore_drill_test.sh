#!/usr/bin/env bash
# Rehearsal of the restore drill (OPS-05 L7) on local resources only: a source
# app from docker-compose.yml (Compose project ldr-drill-test-<random>, storage
# on a temporary bind mount, Solid Queue on as in production, published on
# 127.0.0.1), two tiny images pushed to it with a PAT, a backup by backup.sh
# into a local restic REST server in --append-only mode, and the local fake
# webhook receiver. script/ops/restore_drill.sh then restores that backup into
# its own throwaway Compose project and must pass every check.
#
# The repository's credentials.yml.enc cannot be decrypted without production's
# master key, so the app image gets a test credentials file encrypted with a
# random key (fake Google OAuth values), used by both the source and the drill.
#
# Also checked: an env file that sets SOLID_QUEUE_IN_PUMA stops the drill before
# boot; a blob whose content no longer matches its name (which backup.sh's name
# check lets through) fails the drill; snapshots made from a tampered copy of the
# first backup fail it when they hold no references and no blob files, or a
# file that is not at a digest path; a local image reference under the drill
# address stops the drill before anything is pulled and keeps its image; a
# failing image listing during cleanup fails the drill; a second drill on the
# same port stops at once and leaves the first one alone; with anonymous pull off
# the web list is skipped. After every drill run no container, volume or
# network of a drill project is left.
# Needs docker (Compose 2.24 or later), restic, sqlite3, python3, curl and flock.
# Removes only the containers, networks, volumes, images and temporary files
# this run made.
# Usage: script/ops/restore_drill_test.sh   (exit 0 = all checks passed)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
drill="$here/restore_drill.sh"
run_id=$(python3 -I -c 'import secrets; print(secrets.token_hex(4))')
project=ldr-drill-test-$run_id
base_image=$project-base
app_image=$project-app
rest_image=restic/rest-server:0.14.0
work=$(mktemp -d)
receiver_pid="" rest_id="" compose_started="" images=()

free_port() { python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
source_port=$(free_port)
drill_port=$(free_port)
source_registry=127.0.0.1:$source_port

compose() {
  REGISTRY_HOST=localhost docker compose -p "$project" -f "$root/docker-compose.yml" -f "$work/compose.override.yml" "$@"
}

cleanup() {
  if [ -n "$receiver_pid" ]; then
    kill "$receiver_pid" 2>/dev/null || true
    wait "$receiver_pid" 2>/dev/null || true
  fi
  if [ -n "$compose_started" ]; then
    compose down -v --remove-orphans >/dev/null 2>&1 || true
  fi
  if [ -n "$rest_id" ]; then
    docker rm -f "$rest_id" >/dev/null 2>&1 || true
  fi
  for image in "${images[@]}"; do docker rmi "$image" >/dev/null 2>&1 || true; done
  rm -rf "$work"
}
trap cleanup EXIT

failures=0
pass() { printf 'ok   - %s\n' "$1"; }
fail() {
  printf 'FAIL - %s\n' "$1"
  failures=$((failures + 1))
}

# --- Fake webhook receiver (L1), for backup.sh's notices ---
python3 "$here/fake_webhook_receiver.py" "$work/port" "$work/received" &
receiver_pid=$!
for _ in $(seq 50); do
  [ -s "$work/port" ] && break
  sleep 0.1
done
export NOTIFY_WEBHOOK_FILE="$work/webhook-url"
export NOTIFY_STATE_DIR="$work/notify-state"
printf 'http://127.0.0.1:%s/hook\n' "$(cat "$work/port")" >"$NOTIFY_WEBHOOK_FILE"

# --- Local restic REST server, append-only, and the repository ---
mkdir -p "$work/rest-data"
rest_id=$(docker run -d --name "$project-rest" --user "$(id -u):$(id -g)" \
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

# --- App image with a test credentials file ---
images+=("$base_image")
docker build -q -t "$base_image" "$root" >/dev/null
mkdir -p "$work/gen" "$work/image"
docker run --rm --user "$(id -u):$(id -g)" -v "$work/gen:/out" "$base_image" \
  ruby -rbundler/setup -e '
    require "active_support"
    require "active_support/encrypted_configuration"
    require "securerandom"
    File.write("/out/master.key", ActiveSupport::EncryptedConfiguration.generate_key)
    ActiveSupport::EncryptedConfiguration.new(
      config_path: "/out/credentials.yml.enc", key_path: "/out/master.key",
      env_key: "UNUSED_MASTER_KEY", raise_if_missing_key: true
    ).write(<<~YAML)
      secret_key_base: #{SecureRandom.hex(64)}
      google_oauth:
        client_id: drill-test-client-id
        client_secret: drill-test-client-secret
    YAML
  '
cp "$work/gen/credentials.yml.enc" "$work/image/"
printf 'FROM %s\nCOPY --chmod=644 credentials.yml.enc /rails/config/credentials.yml.enc\n' \
  "$base_image" >"$work/image/Dockerfile"
images+=("$app_image")
docker build -q -t "$app_image" "$work/image" >/dev/null
master_key=$(cat "$work/gen/master.key")

# --- Source app from docker-compose.yml (Solid Queue on, as in production) ---
mkdir -p "$work/storage"
cat >"$work/compose.override.yml" <<EOF
services:
  app:
    build: !reset null
    image: $app_image
    env_file: !reset []
    environment:
      RAILS_MASTER_KEY: $master_key
      REGISTRY_HOST: $source_registry
    volumes: !override
      - $work/storage:/rails/storage
    ports:
      - "$source_registry:80"
EOF
compose_started=1
compose up -d --wait app >/dev/null 2>&1
container=$(compose ps -q app)

# A user with a PAT, which pushes two tiny images to two repositories.
pat_token=$(docker exec "$container" bin/rails runner '
  user = User.create!(email: "drill-test@example.com")
  identity = Identity.create!(user: user, provider: "google_oauth2", uid: "drill-test", email: user.email)
  user.update!(primary_identity: identity)
  raw = PersonalAccessToken.generate_raw
  PersonalAccessToken.create!(identity: identity, name: "drill-test",
    token_digest: Digest::SHA256.hexdigest(raw), prefix: PersonalAccessToken.prefix_for(raw))
  print raw
' | tail -n 1)
printf 'drill-test@example.com %s\n' "$pat_token" >"$work/pat"
export DOCKER_CONFIG="$work/docker-source"
mkdir -p "$DOCKER_CONFIG"
printf '%s' "$pat_token" | docker login "$source_registry" -u drill-test@example.com --password-stdin >/dev/null 2>&1
for name in oldest newest; do
  mkdir -p "$work/img-$name"
  python3 -I -c 'import secrets; print(secrets.token_hex(64))' >"$work/img-$name/payload"
  printf 'FROM scratch\nCOPY payload /payload\n' >"$work/img-$name/Dockerfile"
  images+=("$source_registry/drill/$name:v1")
  docker build -q -t "$source_registry/drill/$name:v1" "$work/img-$name" >/dev/null
  docker push -q "$source_registry/drill/$name:v1" >/dev/null
  sleep 1
done
unset DOCKER_CONFIG
# Remove the local copies so the drill's pulls must download every blob.
docker rmi "$source_registry/drill/oldest:v1" "$source_registry/drill/newest:v1" >/dev/null

# --- Backup with backup.sh ---
export BACKUP_EXCEPTIONS_FILE="$work/malformed-refs"
export BACKUP_LAST_SUCCESS_FILE="$work/backup-state/backup-last-success"
export BACKUP_LOCK_FILE="$work/backup.lock"
export DRILL_LOCK_DIR="$work/drill-locks"
if "$here/backup.sh" "$container" >"$work/backup.out" 2>&1; then
  pass "backup.sh backs up the source registry"
else
  fail "backup.sh backs up the source registry"
  sed 's/^/       /' "$work/backup.out"
fi
good_snapshot=$(restic snapshots --json latest | python3 -I -c 'import json, sys; print(json.load(sys.stdin)[-1]["id"])')

drill_left() {
  {
    docker ps -a --format '{{.Label "com.docker.compose.project"}}'
    docker volume ls --format '{{.Label "com.docker.compose.project"}}'
    docker network ls --format '{{.Label "com.docker.compose.project"}}'
  } | grep -c '^ldr-restore-drill-' || true
}
pulled_left() { docker images --format '{{.Repository}}' | grep -c "^127.0.0.1:$drill_port/" || true; }
left_before=$(drill_left)

# run_drill <description> <expected exit: 0|1> <env file> [references kept]
run_drill() {
  local desc=$1 want=$2 env_file=$3 kept=${4:-0} status=0
  "$drill" "$app_image" "$env_file" "$drill_port" "$work/pat" >"$work/drill.out" 2>&1 || status=$?
  if [ "$status" -eq "$want" ]; then
    pass "$desc (exit $status)"
  else
    fail "$desc (exit $status, want $want)"
    sed 's/^/       /' "$work/drill.out"
  fi
  if [ "$(drill_left)" = "$left_before" ] && [ "$(pulled_left)" = "$kept" ]; then
    pass "$desc: no drill container, volume, network or pulled image left"
  else
    fail "$desc: no drill container, volume, network or pulled image left"
  fi
}

# 1. Solid Queue set in the env file: stopped before boot.
printf 'RAILS_MASTER_KEY=%s\nSOLID_QUEUE_IN_PUMA=false\n' "$master_key" >"$work/drill-queue.env"
run_drill "env file setting SOLID_QUEUE_IN_PUMA stops the drill" 1 "$work/drill-queue.env"
if grep -q 'FAIL count=1' "$work/drill.out" && ! grep -q 'restic restore:' "$work/drill.out"; then
  pass "it stops at the config check, before restoring or booting"
else
  fail "it stops at the config check, before restoring or booting"
fi

# 2. The drill on the backup: every check passes.
printf 'RAILS_MASTER_KEY=%s\n' "$master_key" >"$work/drill.env"
run_drill "restore drill on the backup passes" 0 "$work/drill.env"
for check in "compose config holds no SOLID_QUEUE_IN_PUMA" "no local image reference under" "restic restore" "app up" \
  "queue off: printenv" "DB integrity" "referenced blobs" "blob content" "credentials" "token" \
  "pull: 127.0.0.1:$drill_port" "list: /v2/_catalog" "list: web UI" "queue off: no solid_queue_processes" \
  "cleanup"; do
  if grep -q "^ok   - $check" "$work/drill.out"; then
    pass "drill check passed: $check"
  else
    fail "drill check passed: $check"
  fi
done
if [ "$(grep -c '^ok   - pull: ' "$work/drill.out")" -eq 3 ] &&
  grep -q "^ok   - pull: 127.0.0.1:$drill_port/drill/newest:v1$" "$work/drill.out" &&
  grep -q "^ok   - pull: 127.0.0.1:$drill_port/drill/oldest:v1$" "$work/drill.out" &&
  grep -q "^ok   - pull: 127.0.0.1:$drill_port/drill/newest@sha256:" "$work/drill.out"; then
  pass "drill pulls the newest and oldest tag and the newest by digest"
else
  fail "drill pulls the newest and oldest tag and the newest by digest"
fi
sed 's/^/       | /' "$work/drill.out"

# A local image reference under the drill address: the drill stops before
# restoring or pulling, and the reference still names the same image.
taken_ref=127.0.0.1:$drill_port/drill/oldest:v1
images+=("$taken_ref")
docker tag "$app_image" "$taken_ref"
app_id=$(docker image inspect -f '{{.Id}}' "$app_image")
run_drill "an existing image reference under the drill address stops the drill" 1 "$work/drill.env" 1
if grep -q "^FAIL - local image references under 127.0.0.1:$drill_port/ exist" "$work/drill.out" &&
  ! grep -q 'restic restore:' "$work/drill.out" &&
  [ "$(docker image inspect -f '{{.Id}}' "$taken_ref")" = "$app_id" ]; then
  pass "it stops before restoring and the existing reference keeps its image"
else
  fail "it stops before restoring and the existing reference keeps its image"
fi
docker rmi "$taken_ref" >/dev/null

# Two drills on one port: while the first holds the lock with its images
# pulled (a docker wrapper pauses it before its web list check), a second run
# stops at once with exit 1 and leaves the first one's images and result alone.
mkdir -p "$work/shim-pause"
cat >"$work/shim-pause/docker" <<SHIM
#!/usr/bin/env bash
if [ "\$1" = exec ] && [[ "\$*" == *anonymous_pull_enabled* ]]; then
  touch "$work/shim-pause/paused"
  for _ in \$(seq 600); do
    [ -e "$work/shim-pause/release" ] && break
    sleep 0.1
  done
fi
exec "$(command -v docker)" "\$@"
SHIM
chmod +x "$work/shim-pause/docker"
drill_images() {
  docker images --digests --format '{{.Repository}} {{.Tag}} {{.Digest}} {{.ID}}' |
    grep "^127.0.0.1:$drill_port/" | sort || true
}
first_status=0
PATH="$work/shim-pause:$PATH" "$drill" "$app_image" "$work/drill.env" "$drill_port" "$work/pat" \
  >"$work/drill-first.out" 2>&1 &
first_pid=$!
for _ in $(seq 1200); do
  [ -e "$work/shim-pause/paused" ] && break
  sleep 0.1
done
images_before=$(drill_images)
second_status=0
second_started=$(date +%s)
"$drill" "$app_image" "$work/drill.env" "$drill_port" "$work/pat" >"$work/drill.out" 2>&1 || second_status=$?
second_took=$(($(date +%s) - second_started))
images_after=$(drill_images)
touch "$work/shim-pause/release"
wait "$first_pid" || first_status=$?
if [ -e "$work/shim-pause/paused" ] && [ "$second_status" -eq 1 ] && [ "$second_took" -le 5 ] &&
  grep -q "^FAIL - another restore drill on 127.0.0.1:$drill_port is running" "$work/drill.out" &&
  ! grep -q 'compose config\|cleanup' "$work/drill.out"; then
  pass "a second drill on the same port stops at once with exit 1, cleanup skipped (${second_took} s)"
else
  fail "a second drill on the same port stops at once with exit 1, cleanup skipped (exit $second_status, ${second_took} s)"
  sed 's/^/       /' "$work/drill.out"
fi
if [ "$(grep -c . <<<"$images_before")" -ge 2 ] && [ "$images_after" = "$images_before" ]; then
  pass "the first drill's pulled images are untouched by the second run"
else
  fail "the first drill's pulled images are untouched by the second run (before: $images_before; after: $images_after)"
fi
if [ "$first_status" -eq 0 ] && grep -q '^all checks passed$' "$work/drill-first.out" &&
  [ "$(drill_left)" = "$left_before" ] && [ "$(pulled_left)" = 0 ]; then
  pass "the first drill still passes and cleans up after its own run"
else
  fail "the first drill still passes and cleans up after its own run (exit $first_status)"
  sed 's/^/       /' "$work/drill-first.out"
fi

# The image listing fails during cleanup (a docker wrapper fails every
# "docker images" after the first, which is the check before the pulls).
mkdir -p "$work/shim-images"
cat >"$work/shim-images/docker" <<SHIM
#!/usr/bin/env bash
if [ "\$1" = images ]; then
  n=\$((\$(cat "$work/shim-images/count" 2>/dev/null || echo 0) + 1))
  echo "\$n" >"$work/shim-images/count"
  if [ "\$n" -gt 1 ]; then
    echo "docker images: simulated failure" >&2
    exit 1
  fi
fi
exec "$(command -v docker)" "\$@"
SHIM
chmod +x "$work/shim-images/docker"
status=0
PATH="$work/shim-images:$PATH" "$drill" "$app_image" "$work/drill.env" "$drill_port" "$work/pat" \
  >"$work/drill.out" 2>&1 || status=$?
if [ "$status" -eq 1 ] && grep -q '^FAIL - cleanup: listing images failed$' "$work/drill.out" &&
  [ "$(grep -c '^FAIL' "$work/drill.out")" = "$(grep -c '^FAIL - cleanup:' "$work/drill.out")" ]; then
  pass "a failing image listing during cleanup fails the drill (exit $status)"
else
  fail "a failing image listing during cleanup fails the drill (exit $status)"
  sed 's/^/       /' "$work/drill.out"
fi
docker images --digests --format '{{.Repository}} {{.Tag}} {{.Digest}}' |
  awk -v p="127.0.0.1:$drill_port/" 'index($1, p) == 1 { if ($2 != "<none>") print $1 ":" $2; else print $1 "@" $3 }' |
  xargs -r docker rmi >/dev/null
if [ "$(drill_left)" = "$left_before" ] && [ "$(pulled_left)" = 0 ]; then
  pass "after removing its pulled images no drill resource is left"
else
  fail "after removing its pulled images no drill resource is left"
fi

# 3. A blob whose content no longer matches its name: backup.sh checks names
# only and succeeds; the drill's content check must fail.
blob=$(find "$work/storage/registry/blobs" -type f -size +100c | head -n 1)
printf 'corrupted' >>"$blob"
if "$here/backup.sh" "$container" >"$work/backup.out" 2>&1; then
  pass "backup.sh backs up the registry with a corrupted blob (name check only)"
else
  fail "backup.sh backs up the registry with a corrupted blob (name check only)"
  sed 's/^/       /' "$work/backup.out"
fi
run_drill "restore drill with a corrupted blob fails" 1 "$work/drill.env"
if grep -q '^FAIL - blob content: 1 of ' "$work/drill.out"; then
  pass "the corrupted blob is reported by the content check"
else
  fail "the corrupted blob is reported by the content check"
fi

# backup_tampered <name> <function>: restores the first backup into a folder,
# runs the function on it and backs the folder up; the drill takes that latest.
backup_tampered() {
  local dir=$work/tamper-$1
  mkdir -p "$dir"
  restic restore "$good_snapshot" --target "$dir" >/dev/null
  "$2" "$dir"
  (cd "$dir" && restic backup -q backup-staging registry/blobs >/dev/null)
}
empty_registry() {
  sqlite3 "$1/backup-staging/production.sqlite3" 'DELETE FROM layers; UPDATE manifests SET config_digest = NULL'
  find "$1/registry/blobs" -mindepth 1 -delete
}
stray_files() {
  local blob
  blob=$(find "$1/registry/blobs" -type f ! -name '00*' | head -n 1)
  mkdir -p "$1/registry/blobs/sha256/00"
  cp "$blob" "$1/registry/blobs/sha256/00/"
  printf 'note' >"$1/registry/blobs/notes.txt"
}

# 4. No references and no blob files: an empty list is not "0 missing".
backup_tampered empty empty_registry
run_drill "restore drill with no references and no blob files fails" 1 "$work/drill.env"
if grep -q '^FAIL - referenced blobs: 0 references, 0 blob files' "$work/drill.out" &&
  grep -q '^       error: no references read from the restored main DB$' "$work/drill.out" &&
  grep -q '^       error: no files under registry/blobs$' "$work/drill.out"; then
  pass "empty reference list and empty blob folder are both reported"
else
  fail "empty reference list and empty blob folder are both reported"
fi

# 5. Files not at a digest path (wrong prefix folder, stray file); anonymous
# pull is off.
backup_tampered stray stray_files
printf 'RAILS_MASTER_KEY=%s\nREGISTRY_ANONYMOUS_PULL=false\n' "$master_key" >"$work/drill-private.env"
run_drill "restore drill with files not at a digest path fails" 1 "$work/drill-private.env"
if grep -q '^FAIL - blob content: 0 of 4 files do not match their digest, 2 files are not at a digest path' "$work/drill.out" &&
  grep -q '^       not a digest path: notes.txt$' "$work/drill.out" &&
  grep -q '^       not a digest path: sha256/00/' "$work/drill.out" &&
  grep -q '^ok   - referenced blobs: ' "$work/drill.out"; then
  pass "files not at a digest path are reported by the content check"
else
  fail "files not at a digest path are reported by the content check"
fi
if grep -q '^skip - list: web UI needs a Google sign-in' "$work/drill.out" &&
  grep -q '^ok   - list: /v2/_catalog' "$work/drill.out"; then
  pass "with anonymous pull off the web list is skipped and the catalog checked"
else
  fail "with anonymous pull off the web list is skipped and the catalog checked"
fi

if [ "$failures" -ne 0 ]; then
  printf '%d check(s) failed\n' "$failures"
  exit 1
fi
printf 'all checks passed\n'
