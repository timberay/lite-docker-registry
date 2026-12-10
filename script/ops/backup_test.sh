#!/usr/bin/env bash
# Automated check for script/ops/backup.sh (OPS-05 L2) on local resources only:
# an app container from docker-compose.yml (project ldr-backup-test, storage on a
# temporary bind mount instead of the named volume, no .env), a local restic REST
# server in --append-only mode, and the local fake webhook receiver.
# Needs docker (Compose 2.24 or later), restic, sqlite3, python3, curl and flock.
# Removes every container, network, volume and temporary file it made.
# Usage: script/ops/backup_test.sh   (exit 0 = all checks passed)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
backup="$here/backup.sh"
project=ldr-backup-test
rest_name=ldr-backup-test-rest
rest_image=restic/rest-server:0.14.0
work=$(mktemp -d)
receiver_pid=""

compose() {
  REGISTRY_HOST=localhost docker compose -p "$project" \
    -f "$root/docker-compose.yml" -f "$work/compose.override.yml" "$@"
}

cleanup() {
  if [ -n "$receiver_pid" ]; then
    kill "$receiver_pid" 2>/dev/null || true
    wait "$receiver_pid" 2>/dev/null || true
  fi
  if [ -e "$work/compose.override.yml" ]; then
    compose down -v --remove-orphans >/dev/null 2>&1 || true
  fi
  docker rm -f "$rest_name" >/dev/null 2>&1 || true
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
docker run -d --name "$rest_name" --user "$(id -u):$(id -g)" \
  -e DISABLE_AUTHENTICATION=1 -e OPTIONS=--append-only \
  -v "$work/rest-data:/data" -p 127.0.0.1::8000 "$rest_image" >/dev/null
rest_port=$(docker port "$rest_name" 8000/tcp | head -n 1 | sed 's/.*://')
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
compose up -d --build --wait app >/dev/null 2>&1
container=$(compose ps -q app)

export BACKUP_EXCEPTIONS_FILE="$work/malformed-refs"
export BACKUP_LAST_SUCCESS_FILE="$work/backup-last-success"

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

if [ "$failures" -ne 0 ]; then
  printf '%d check(s) failed\n' "$failures"
  exit 1
fi
printf 'all checks passed\n'
