#!/usr/bin/env bash
# Restore drill (OPS-05, plan docs/research/2026-12-11-ops-05-backup-monitoring-plan.md
# 4.6): restores a restic snapshot made by backup.sh into a throwaway Compose
# project that runs only the app on 127.0.0.1:<port> (no Caddy, Solid Queue off),
# runs the 4.6 checks, prints the time taken and removes what it made.
#
# Usage: restore_drill.sh <app-image> <env-file> <port> <pat-file>
#   app-image  image of the commit production runs (Compose: `docker build -t
#              <name> .` at that commit; Kamal: the deployed image). Not removed.
#   env-file   drill env file holding production's RAILS_MASTER_KEY (and any
#              other production settings to keep). It must not hold
#              SOLID_QUEUE_IN_PUMA. REGISTRY_HOST, RAILS_FORCE_SSL and
#              RAILS_ASSUME_SSL are overridden for 127.0.0.1:<port>.
#   port       free host port; the app listens on 127.0.0.1:<port> only
#   pat-file   one line "<email> <token>": a PAT production used
#
# Environment:
#   RESTIC_REPOSITORY, RESTIC_PASSWORD_FILE and other restic variables (required)
#   DRILL_SNAPSHOT          snapshot to restore, default latest
#   BACKUP_EXCEPTIONS_FILE  malformed references allowed (plan Q7), same file,
#                           format and default as backup.sh
#   TMPDIR                  where the snapshot is restored; needs its size free
#   DRILL_LOCK_DIR          folder of the per-port lock files, default /run/lock
#
# One drill per drill address: a run holds an exclusive lock (flock) on
# $DRILL_LOCK_DIR/lite-docker-registry-restore-drill-<port>.lock from before the
# image reference check to the end of cleanup. A run that cannot take it stops
# at once (exit 1) without touching anything, cleanup included. The drill address
# 127.0.0.1:<port> is for drills only: nothing outside a drill may create image
# references under it while a drill runs (cleanup removes all of them).
# All drills on a host must use the same DRILL_LOCK_DIR (default /run/lock); set it only to isolate tests.
#
# Checklist (plan 4.6 steps; [script] = done here, [manual] = by the operator):
#   1. [manual] Use a host or VM other than the production server (Q9 (A)).
#      Before the drill record production's `docker ps` list and open ports
#      (`ss -tlnp`); during it check https://<production host>/up returns 200;
#      after it compare both lists ("no effect on production" row).
#   2. [manual] Build or pull the image of the commit production runs. The owner
#      writes production's master key into the env file (never record the
#      value); write the PAT file. Keep both files root-only; delete them after.
#      Copy the stage 1 malformed reference list (Q7) to BACKUP_EXCEPTIONS_FILE.
#   3. [script] Before boot: `docker compose config` of the drill project
#      succeeds and holds no SOLID_QUEUE_IN_PUMA (step 4); stop otherwise.
#   4. [script] `restic restore` of the snapshot; main, cache and cable DB copies
#      into a new storage folder, blobs into registry/blobs, owner uid 1000. The
#      queue DB copy stays outside the storage folder (Q10, empty queue DB).
#   5. [script] Boot; `printenv SOLID_QUEUE_IN_PUMA` in the app prints nothing
#      and exits 1.
#   6. [script] The checks of the 4.6 table, one "ok"/"FAIL" line each, then the
#      time from the start of `restic restore` to the last successful pull (RTO).
#   7. [script] Removes the drill containers, network, volumes, every image
#      reference under 127.0.0.1:<port>/ and the restored files, and checks with
#      list commands that none is left; a failed removal or listing fails the
#      drill. Before restoring, the drill stops (exit 1, nothing pulled) if any
#      local image reference under 127.0.0.1:<port>/ already exists, so all it
#      removes were made by its pulls. [manual] Remove the env and PAT files.
#   Not checked: Google sign-in (the drill address is not an OAuth redirect URI;
#   the credential decryption check stands in for it).
#
# Checks (plan 4.6 table, without "no effect on production"):
#   app up         container healthy and http://127.0.0.1:<port>/up = 200
#   queue off      printenv as in 5; at the end, no solid_queue_processes row
#                  created or heartbeating since the boot started
#   DB integrity   PRAGMA integrity_check = ok on the 3 restored DBs and the
#                  snapshot's queue DB copy
#   referenced     plan 4.3 rule on the restored main DB: every layer/config
#   blobs          digest has a file, no malformed reference outside the
#                  exceptions file, the blob folder listing reads without error;
#                  no references or no blob files at all is a failure
#   blob content   every file under registry/blobs sits at a digest path
#                  (<alg>/<first 2 hex>/<hex>) and its digest, recomputed with
#                  its algorithm, equals its name (all files)
#   orphan files   blob files without a blobs row: counted only
#   credentials    bin/rails runner prints whether the Google OAuth client id
#                  and secret decrypt (true/false only)
#   token          docker login to 127.0.0.1:<port> with the PAT
#   pull           newest and oldest pushed tag by tag, newest by digest
#   list           /v2/_catalog and the web UI repository list count equal the
#                  snapshot main DB's repositories rows (web UI skipped, not
#                  failed, only when the app's anonymous pull setting is off and
#                  / redirects to /sign_in: it needs a Google sign-in)
#
# Run as root (it sets the restored files' owner to uid 1000). Exit status: 0 all
# checks passed; 1 a check or step failed; 2 usage error. Needs bash, docker
# (Compose 2.24 or later), restic, sqlite3, python3, curl, flock and realpath. Prints no
# secret values.
set -euo pipefail

exceptions_file=${BACKUP_EXCEPTIONS_FILE:-/etc/lite-docker-registry/backup-malformed-refs}
snapshot=${DRILL_SNAPSHOT:-latest}

if [ "$#" -ne 4 ]; then
  echo "usage: restore_drill.sh <app-image> <env-file> <port> <pat-file>" >&2
  exit 2
fi
image=$1
env_file=$(realpath -m -- "$2")
port=$3
pat_file=$4
registry=127.0.0.1:$port

failures=0
pass() { printf 'ok   - %s\n' "$1"; }
failed() {
  printf 'FAIL - %s\n' "$1"
  failures=$((failures + 1))
}
die() {
  printf 'FAIL - %s\n' "$1"
  echo "restore_drill.sh: stopped" >&2
  exit 1
}

pat_email="" pat_token=""
read -r pat_email pat_token <"$pat_file" || true
[ -n "$pat_email" ] && [ -n "$pat_token" ] || die "PAT file $pat_file is not one line '<email> <token>'"

# Taken before anything else is touched; held until the process exits.
lock_dir=${DRILL_LOCK_DIR:-/run/lock}
lock_file=$lock_dir/lite-docker-registry-restore-drill-$port.lock
mkdir -p "$lock_dir" || die "creating $lock_dir failed"
exec 9>>"$lock_file" || die "opening $lock_file failed"
flock -n 9 || die "another restore drill on $registry is running ($lock_file)"

project=ldr-restore-drill-$(python3 -I -c 'import secrets; print(secrets.token_hex(4))')
work=$(mktemp -d)
compose_file=$work/compose.yml
own_registry=""
compose() { docker compose -p "$project" -f "$compose_file" "$@"; }

# registry_refs: prints the local image references under $registry/, one per
# line (repo:tag, and repo@digest); fails when the image listing fails.
registry_refs() {
  local out
  out=$(docker images --digests --format '{{.Repository}} {{.Tag}} {{.Digest}}') || return 1
  awk -v prefix="$registry/" 'index($1, prefix) == 1 {
    if ($2 != "<none>") print $1 ":" $2
    if ($3 != "<none>") print $1 "@" $3
  }' <<<"$out"
}

# cleanup: returns 1 when a removal or a listing fails or something is left.
cleanup() {
  local problems=() ref kind left
  compose down -v --remove-orphans >/dev/null 2>&1 || problems+=("docker compose down failed")
  # Every reference under $registry/ was made by this run (checked at the
  # start), so all are removed: tags first, then digests the engine kept.
  if [ -n "$own_registry" ]; then
    local round refs
    for round in tags digests; do
      refs=$(registry_refs) || { problems+=("listing images failed"); break; }
      if [ "$round" = tags ]; then refs=$(grep -v '@' <<<"$refs" || true); fi
      while IFS= read -r ref; do
        [ -z "$ref" ] || docker rmi "$ref" >/dev/null 2>&1 || problems+=("docker rmi $ref failed")
      done <<<"$refs"
    done
    if refs=$(registry_refs); then
      [ -z "$refs" ] || problems+=("images left: $(tr '\n' ' ' <<<"$refs")")
    else
      problems+=("listing images failed")
    fi
  fi
  rm -rf "$work" || problems+=("removing $work failed")
  [ ! -e "$work" ] || problems+=("$work is left")
  for kind in container volume network; do
    if [ "$kind" = container ]; then
      left=$(docker ps -aq --filter "label=com.docker.compose.project=$project") ||
        { problems+=("listing containers failed"); continue; }
    else
      left=$(docker "$kind" ls -q --filter "label=com.docker.compose.project=$project") ||
        { problems+=("listing ${kind}s failed"); continue; }
    fi
    [ -z "$left" ] || problems+=("${kind}s left: $(tr '\n' ' ' <<<"$left")")
  done
  if [ "${#problems[@]}" -eq 0 ]; then
    echo "ok   - cleanup: no container, volume, network, pulled image or file of $project left"
    return 0
  fi
  printf 'FAIL - cleanup: %s\n' "${problems[@]}"
  return 1
}
trap 'cleanup || exit 1' EXIT

cat >"$compose_file" <<EOF
services:
  app:
    image: "$image"
    env_file: "$env_file"
    environment:
      REGISTRY_HOST: "$registry"
      RAILS_FORCE_SSL: "false"
      RAILS_ASSUME_SSL: "false"
    volumes:
      - "$work/storage:/rails/storage"
    ports:
      - "$registry:80"
    healthcheck:
      test: ["CMD", "curl", "-fsS", "http://localhost:80/up"]
      interval: 5s
      timeout: 5s
      retries: 36
      start_period: 90s
EOF

# 3. Solid Queue must stay off: no injection path may set the variable. The
# config output holds the env file's values, so it is never printed.
config=$(compose config 2>/dev/null) || die "docker compose config failed (CONFIG_FAILED)"
count=$(printf '%s\n' "$config" | grep -c SOLID_QUEUE_IN_PUMA || true)
[ "$count" -eq 0 ] || die "SOLID_QUEUE_IN_PUMA is set (FAIL count=$count); remove it from $env_file"
pass "compose config holds no SOLID_QUEUE_IN_PUMA (PASS)"
# The pulls must not touch images that are already local: stop if any image
# reference under the drill address exists, so all of them at cleanup are ours.
existing=$(registry_refs) || die "listing local images failed"
[ -z "$existing" ] || die "local image references under $registry/ exist; remove them or use another port: $(tr '\n' ' ' <<<"$existing")"
own_registry=1
pass "no local image reference under $registry/ before the drill"

# 4.
started=$(date +%s)
restored=$(restic restore "$snapshot" --target "$work/restore" 2>&1) ||
  die "restic restore of $snapshot failed: $(tail -n 3 <<<"$restored")"
pass "restic restore: $(head -n 1 <<<"$restored")"
staging=$work/restore/backup-staging
mkdir -p "$work/storage/registry"
for db in production production_cache production_cable; do
  cp "$staging/$db.sqlite3" "$work/storage/$db.sqlite3" || die "the snapshot has no $db DB copy"
done
mv "$work/restore/registry/blobs" "$work/storage/registry/blobs" || die "the snapshot has no registry/blobs"
chown -R 1000:1000 "$work/storage" || die "setting the owner of the restored files to uid 1000 failed"

# 5. T_start for the queue check, in the format Rails stores (UTC).
t_start=$(date -u '+%Y-%m-%d %H:%M:%S')
compose up -d --wait app >"$work/up.out" 2>&1 || {
  tail -n 5 "$work/up.out"
  compose logs --tail 30 app
  die "the restored app did not become healthy"
}
container=$(compose ps -q app)
if curl -fsS -o /dev/null "http://$registry/up"; then
  pass "app up: container healthy, http://$registry/up = 200"
else
  failed "app up: http://$registry/up = 200"
fi
status=0
value=$(docker exec "$container" printenv SOLID_QUEUE_IN_PUMA) || status=$?
if [ -z "$value" ] && [ "$status" -eq 1 ]; then
  pass "queue off: printenv SOLID_QUEUE_IN_PUMA prints nothing, exit 1"
else
  failed "queue off: printenv SOLID_QUEUE_IN_PUMA prints nothing, exit 1 (exit $status)"
fi

# 6. DB integrity. The restored DBs are read inside the app (as its user, so no
# journal file gets another owner); the queue copy outside the volume on the host.
integrity=""
for db in production production_cache production_cable; do
  integrity+="$db=$(docker exec "$container" sqlite3 "/rails/storage/$db.sqlite3" 'PRAGMA integrity_check' 2>&1 | head -n 3) "
done
integrity+="production_queue(copy)=$(sqlite3 "$staging/production_queue.sqlite3" 'PRAGMA integrity_check' 2>&1 | head -n 3)"
if [ "$integrity" = "production=ok production_cache=ok production_cable=ok production_queue(copy)=ok" ]; then
  pass "DB integrity: $integrity"
else
  failed "DB integrity: $integrity"
fi

# Referenced blobs, blob content, orphan files (plan 4.3 rule, hex-encoded as in
# backup.sh so any stored value survives the trip).
refs_ok=1
docker exec "$container" sqlite3 /rails/storage/production.sqlite3 "
  SELECT hex(r.name), hex(m.digest), hex(b.digest) FROM layers l
    JOIN manifests m ON m.id = l.manifest_id
    JOIN repositories r ON r.id = m.repository_id
    JOIN blobs b ON b.id = l.blob_id
  UNION
  SELECT hex(r.name), hex(m.digest), hex(m.config_digest) FROM manifests m
    JOIN repositories r ON r.id = m.repository_id
    WHERE m.config_digest IS NOT NULL" >"$work/refs" || refs_ok=0
docker exec "$container" sqlite3 /rails/storage/production.sqlite3 \
  "SELECT hex(digest) FROM blobs" >"$work/rows" || refs_ok=0
if [ "$refs_ok" -eq 0 ]; then
  failed "referenced blobs: reading references from the restored main DB failed"
fi
exceptions=/dev/null
if [ -e "$exceptions_file" ]; then exceptions=$exceptions_file; fi
if [ "$refs_ok" -eq 1 ]; then
  blob_status=0
  python3 -I - "$work/refs" "$work/rows" "$work/storage/registry/blobs" "$exceptions" <<'PY' || blob_status=$?
import hashlib, json, os, re, sys

# Same as BlobStore::DIGEST_FORMAT (app/services/blob_store.rb).
DIGEST = re.compile(r"\A(?:sha256:[0-9a-fA-F]{64}|sha512:[0-9a-fA-F]{128})\Z")
BLOB_PATH = re.compile(r"\A(sha256|sha512)/([0-9a-fA-F]{2})/([0-9a-fA-F]+)\Z")
refs_path, rows_path, root, exceptions_path = sys.argv[1:]

def text(h):
    return bytes.fromhex(h).decode("utf-8", "surrogateescape")

refs = set()
for line in open(refs_path):
    repo, manifest, ref = (text(f) for f in line.rstrip("\n").split("|"))
    refs.add((repo, manifest, ref))
rows = {text(line.strip()) for line in open(rows_path) if line.strip()}

errors = []
stored = {}
unrecognized = []
for dirpath, _, names in os.walk(root, onerror=errors.append):
    for name in names:
        rel = os.path.relpath(os.path.join(dirpath, name), root)
        m = BLOB_PATH.match(rel)
        if (m and m.group(3).startswith(m.group(2))
                and DIGEST.match(f"{m.group(1)}:{m.group(3)}")):
            stored[f"{m.group(1)}:{m.group(3)}"] = os.path.join(dirpath, name)
        else:
            unrecognized.append(rel)
# An empty list is never "0 missing" (plan 4.3 rule).
if not refs:
    errors.append("no references read from the restored main DB")
if not stored and not unrecognized:
    errors.append("no files under registry/blobs")

excused = set()
for n, line in enumerate(open(exceptions_path, encoding="utf-8", errors="surrogateescape"), 1):
    if not line.strip():
        continue
    try:
        e = json.loads(line)
        excused.add((e["repository"], e["manifest"], e["reference"]))
    except (ValueError, KeyError, TypeError):
        errors.append(f"exceptions file line {n} is not a valid entry")

failed = False
malformed = sorted(r for r in refs if not DIGEST.match(r[2]) and r not in excused)
missing = sorted({r[2] for r in refs if DIGEST.match(r[2])} - set(stored))
summary = (f"{len(refs)} references, {len(stored)} blob files, {len(missing)} missing, "
           f"{len(malformed)} malformed not in the exceptions file")
if errors or missing or malformed:
    failed = True
    print(f"FAIL - referenced blobs: {summary}")
    for e in errors:
        print(f"       error: {e}")
    for d in missing[:20]:
        print(f"       missing: {d}")
    for repo, manifest, ref in malformed[:20]:
        print("       malformed: " + json.dumps({"repository": repo, "manifest": manifest, "reference": ref}))
else:
    print(f"ok   - referenced blobs: {summary}")

bad = []
size = 0
for digest, path in sorted(stored.items()):
    algorithm, hexdigest = digest.split(":", 1)
    h = hashlib.new(algorithm)
    try:
        with open(path, "rb") as f:
            while chunk := f.read(1 << 20):
                h.update(chunk)
                size += len(chunk)
    except OSError as e:
        bad.append(f"{digest} ({e.strerror})")
        continue
    if h.hexdigest() != hexdigest.lower():
        bad.append(digest)
if bad or unrecognized or not stored:
    failed = True
    print(f"FAIL - blob content: {len(bad)} of {len(stored)} files do not match their digest, "
          f"{len(unrecognized)} files are not at a digest path")
    for d in bad[:20]:
        print(f"       mismatch: {d}")
    for rel in sorted(unrecognized)[:20]:
        print(f"       not a digest path: {rel}")
else:
    print(f"ok   - blob content: all {len(stored)} files ({size} bytes) match their digest")

orphans = len(set(stored) - rows)
print(f"info - orphan files (no blobs row, recorded only): {orphans}")
sys.exit(1 if failed else 0)
PY
  if [ "$blob_status" -ne 0 ]; then failures=$((failures + 1)); fi
fi

# Credentials: only true/false is printed.
decrypts=$(docker exec "$container" bin/rails runner \
  'c = Rails.application.credentials; print [c.dig(:google_oauth, :client_id), c.dig(:google_oauth, :client_secret)].all?(&:present?)' \
  2>/dev/null | tail -n 1) || decrypts="error"
if [ "$decrypts" = true ]; then
  pass "credentials: Google OAuth client id and secret decrypt (true)"
else
  failed "credentials: Google OAuth client id and secret decrypt ($decrypts)"
fi

# Token and pulls, with a Docker client config of the drill's own.
export DOCKER_CONFIG=$work/docker-config
mkdir -p "$DOCKER_CONFIG"
if printf '%s' "$pat_token" | docker login "$registry" -u "$pat_email" --password-stdin >"$work/login.out" 2>&1; then
  pass "token: docker login $registry with the PAT"
else
  failed "token: docker login $registry with the PAT ($(tail -n 1 "$work/login.out"))"
fi
# Known images from the snapshot main DB copy: the newest and the oldest pushed tag.
tag_query="SELECT r.name, t.name, m.digest FROM tags t
  JOIN repositories r ON r.id = t.repository_id JOIN manifests m ON m.id = t.manifest_id"
newest=$(sqlite3 "$staging/production.sqlite3" "$tag_query ORDER BY t.pushed_at DESC, t.id DESC LIMIT 1") || newest=""
oldest=$(sqlite3 "$staging/production.sqlite3" "$tag_query ORDER BY t.pushed_at ASC, t.id ASC LIMIT 1") || oldest=""
if [ -z "$newest" ] || [ "$newest" = "$oldest" ]; then
  failed "pull: the snapshot needs 2 or more tags (newest '$newest', oldest '$oldest')"
else
  IFS='|' read -r new_repo new_tag new_digest <<<"$newest"
  IFS='|' read -r old_repo old_tag _ <<<"$oldest"
  for ref in "$registry/$new_repo:$new_tag" "$registry/$old_repo:$old_tag" "$registry/$new_repo@$new_digest"; do
    if docker pull -q "$ref" >"$work/pull.out" 2>&1; then
      pass "pull: $ref"
    else
      failed "pull: $ref ($(tail -n 1 "$work/pull.out"))"
    fi
  done
fi
finished=$(date +%s)

# List: catalog (all pages) and web UI against the snapshot main DB copy.
want_repos=$(sqlite3 "$staging/production.sqlite3" 'SELECT count(*) FROM repositories') || want_repos=error
catalog=$(DRILL_PAT="$pat_email:$pat_token" python3 -I - "http://$registry" <<'PY' 2>&1
import base64, json, os, re, sys, urllib.request
base = sys.argv[1]
auth = "Basic " + base64.b64encode(os.environ["DRILL_PAT"].encode()).decode()
url, names = base + "/v2/_catalog?n=1000", []
while url:
    with urllib.request.urlopen(urllib.request.Request(url, headers={"Authorization": auth})) as r:
        names += json.load(r)["repositories"]
        link = re.match(r'<([^>]+)>;\s*rel="next"', r.headers.get("Link", ""))
    url = base + link.group(1) if link else None
print(len(names))
PY
) || catalog="error: $(tail -n 1 <<<"$catalog")"
if [ "$catalog" = "$want_repos" ]; then
  pass "list: /v2/_catalog has $catalog repositories = snapshot main DB rows"
else
  failed "list: /v2/_catalog has $catalog repositories, snapshot main DB rows $want_repos"
fi
web_status=$(curl -sS -o "$work/index.html" -w '%{http_code} %{redirect_url}' "http://$registry/") || web_status=error
anonymous_pull=$(docker exec "$container" bin/rails runner \
  'print Rails.configuration.x.registry.anonymous_pull_enabled' 2>/dev/null | tail -n 1) || anonymous_pull=error
if [ "$web_status" = "200 " ]; then
  web=$(grep -o 'href="/repositories/[^"?#]*"' "$work/index.html" | sort -u | wc -l | tr -d ' ')
  if [ "$web" = "$want_repos" ]; then
    pass "list: web UI shows $web repositories = snapshot main DB rows"
  else
    failed "list: web UI shows $web repositories, snapshot main DB rows $want_repos"
  fi
elif [ "$anonymous_pull" = false ] && [ "$web_status" = "302 http://$registry/sign_in" ]; then
  printf 'skip - list: web UI needs a Google sign-in (anonymous pull off); catalog checked\n'
else
  failed "list: web UI answered '$web_status' with anonymous pull $anonymous_pull"
fi

# Queue off until the end of the checks.
processes=$(docker exec "$container" sqlite3 /rails/storage/production_queue.sqlite3 \
  "SELECT count(*) FROM solid_queue_processes
   WHERE created_at >= '$t_start' OR last_heartbeat_at >= '$t_start'" 2>&1) || processes="error: $processes"
if [ "$processes" = 0 ]; then
  pass "queue off: no solid_queue_processes row since $t_start UTC"
else
  failed "queue off: solid_queue_processes rows since $t_start UTC: $processes"
fi

echo "time (RTO on this host): $((finished - started)) s from the start of restic restore to the last pull"
trap - EXIT
cleanup || failures=$((failures + 1))
if [ "$failures" -ne 0 ]; then
  printf '%d check(s) failed\n' "$failures"
  exit 1
fi
printf 'all checks passed\n'
