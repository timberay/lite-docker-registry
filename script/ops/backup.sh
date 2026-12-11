#!/usr/bin/env bash
# Daily off-host backup of the registry's storage with restic (OPS-05, plan
# docs/research/2026-12-11-ops-05-backup-monitoring-plan.md 4.3-4.4).
#
# Usage: backup.sh <app-container>   (Compose or Kamal app container name or ID)
#
# Steps (plan 4.4):
#   1. Empty /rails/storage/backup-staging inside the container.
#   2. VACUUM INTO the 4 SQLite DBs into it (main DB first; that is T0).
#   3. PRAGMA integrity_check on each copy must print "ok".
#   4. restic backup of backup-staging and registry/blobs (without *.tmp) as one
#      snapshot, run on the host from the container's /rails/storage mount, so
#      the snapshot paths are /backup-staging/... and /registry/blobs/...
#   5. Check the snapshot (plan 4.3 rule): every digest the main DB copy refers
#      to (layers -> blobs.digest, manifests.config_digest) must be a file in the
#      snapshot listing (restic ls). It fails on any missing blob, on any
#      malformed reference not in the exceptions file, when the reference query
#      or restic ls fails, and when the listing lacks the snapshot itself or any
#      of the 4 DB copies (an empty listing is never "0 missing").
#   7. On success write the success time, then send "ok"; on failure send
#      "critical" (check name "backup") through notify.sh next to this script.
#      A run whose success time cannot be written is a failure and keeps the
#      previous time. Once the time is written the backup counts as successful
#      (exit 0) even if the "ok" notice cannot be sent; that send failure is
#      only reported on stderr.
#   8. Remove backup-staging (also after a failure).
# Retention (step 6, restic forget --prune) runs on the target host, not here.
#
# Success time record (read by the backup-age monitor): $BACKUP_LAST_SUCCESS_FILE
# holds one line with the Unix time in seconds (UTC epoch) at which the last
# successful run finished, e.g. "1765411200". It is replaced atomically and
# only after a successful run.
#
# Only one run per container at a time: a run holds an exclusive lock (flock)
# on $BACKUP_LOCK_FILE for its whole length. The default path carries the
# container's name, so runs against the same container (and so the same staging
# folder) block each other whatever their other settings. A run that finds the
# lock taken does not touch the staging folder; it fails and alerts instead of
# skipping, because an overlapping run means the previous one is stuck or slow.
#
# Exceptions file (plan Q7: malformed references recorded in stage 1, allowed
# only until the SEC-01 clean-up): one JSON object per line,
#   {"repository": "<name>", "manifest": "<manifest digest>", "reference": "<value>"}
# A malformed reference is excused only when all three match exactly. Blank
# lines are ignored; a missing file means no exceptions. A failed run prints
# each malformed reference not in the file in this format.
#
# Environment:
#   RESTIC_REPOSITORY, RESTIC_PASSWORD_FILE and other restic variables (required;
#                         keep them in a root-only file)
#   BACKUP_EXCEPTIONS_FILE    default /etc/lite-docker-registry/backup-malformed-refs
#   BACKUP_LAST_SUCCESS_FILE  default /var/lib/lite-docker-registry/backup-last-success
#   BACKUP_LOCK_FILE          default /run/lock/lite-docker-registry-backup-<container name>.lock
#   NOTIFY_WEBHOOK_FILE, NOTIFY_STATE_DIR  passed to notify.sh
#
# Runs as root on the host (it reads the storage volume). Exit status: 0 backup
# verified and success time written; 1 backup failed (alert sent or attempted);
# 2 usage error. Needs bash, docker, restic, flock, python3 and what notify.sh needs.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
exceptions_file=${BACKUP_EXCEPTIONS_FILE:-/etc/lite-docker-registry/backup-malformed-refs}
last_success_file=${BACKUP_LAST_SUCCESS_FILE:-/var/lib/lite-docker-registry/backup-last-success}
staging=/rails/storage/backup-staging
dbs=(production production_cache production_queue production_cable)

if [ "$#" -ne 1 ]; then
  echo "usage: backup.sh <app-container>" >&2
  exit 2
fi
container=$1

# fail <message>: alert and stop.
fail() {
  echo "backup.sh: FAILED: $1" >&2
  "$here/notify.sh" backup critical "$1" || echo "backup.sh: sending the alert failed" >&2
  exit 1
}

# Take the lock before anything that touches the staging folder, so a run that
# cannot get it leaves the running one alone. The name comes from docker, so a
# container given by ID or by name gets the same lock.
name=$(docker inspect -f '{{.Name}}' "$container") || fail "container $container not found"
lock_file=${BACKUP_LOCK_FILE:-/run/lock/lite-docker-registry-backup-${name#/}.lock}
mkdir -p "$(dirname "$lock_file")" || fail "creating the folder of $lock_file failed"
exec 9>>"$lock_file" || fail "opening $lock_file failed"
flock -n 9 || fail "another backup run is still in progress"

work=$(mktemp -d)
cleanup() {
  docker exec "$container" rm -rf "$staging" ||
    echo "backup.sh: could not remove $staging; the next run empties it" >&2
  rm -rf "$work"
}
trap cleanup EXIT

storage=$(docker inspect -f \
  '{{range .Mounts}}{{if eq .Destination "/rails/storage"}}{{.Source}}{{end}}{{end}}' \
  "$container") || fail "container $container not found"
[ -n "$storage" ] || fail "container $container has no /rails/storage mount"

# 1.
docker exec "$container" sh -c "rm -rf $staging && mkdir $staging" ||
  fail "emptying $staging failed"

# 2.
for db in "${dbs[@]}"; do
  docker exec "$container" sqlite3 -cmd '.timeout 60000' "/rails/storage/$db.sqlite3" \
    "VACUUM INTO '$staging/$db.sqlite3'" || fail "VACUUM INTO of $db failed"
  if [ "$db" = production ]; then echo "T0 (main DB snapshot): $(date -u +%FT%TZ)"; fi
done

# 3.
for db in "${dbs[@]}"; do
  result=$(docker exec "$container" sqlite3 "$staging/$db.sqlite3" 'PRAGMA integrity_check') ||
    fail "integrity_check of $db could not run"
  [ "$result" = ok ] || fail "integrity_check of $db: $(head -n 3 <<<"$result")"
done

# 4.
(cd "$storage" && restic backup --json --exclude '*.tmp' backup-staging registry/blobs) \
  >"$work/backup.json" || fail "restic backup failed"
snapshot=$(python3 -I -c '
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    if msg.get("message_type") == "summary":
        print(msg["snapshot_id"])
' <"$work/backup.json") || fail "restic backup output unreadable"
[ -n "$snapshot" ] || fail "restic backup reported no snapshot"
echo "snapshot: $snapshot"

# 5. References are read from the main DB copy that went into the snapshot,
# hex-encoded so any stored value survives the trip intact.
docker exec "$container" sqlite3 "$staging/production.sqlite3" "
  SELECT hex(r.name), hex(m.digest), hex(b.digest) FROM layers l
    JOIN manifests m ON m.id = l.manifest_id
    JOIN repositories r ON r.id = m.repository_id
    JOIN blobs b ON b.id = l.blob_id
  UNION
  SELECT hex(r.name), hex(m.digest), hex(m.config_digest) FROM manifests m
    JOIN repositories r ON r.id = m.repository_id
    WHERE m.config_digest IS NOT NULL" >"$work/refs" ||
  fail "reading references from the main DB copy failed"
restic ls --json "$snapshot" >"$work/ls.json" ||
  fail "restic ls of snapshot $snapshot failed"
exceptions=/dev/null
if [ -e "$exceptions_file" ]; then exceptions=$exceptions_file; fi
verdict=$(python3 -I - "$snapshot" "$work/refs" "$work/ls.json" "$exceptions" "${dbs[@]}" <<'PY'
import json, re, sys

# Same as BlobStore::DIGEST_FORMAT (app/services/blob_store.rb).
DIGEST = re.compile(r"\A(?:sha256:[0-9a-fA-F]{64}|sha512:[0-9a-fA-F]{128})\Z")
BLOB_PATH = re.compile(r"\A/registry/blobs/(sha256|sha512)/([0-9a-fA-F]{2})/([0-9a-fA-F]+)\Z")
snapshot, refs_path, ls_path, exceptions_path, *dbs = sys.argv[1:]

def text(h):
    return bytes.fromhex(h).decode("utf-8", "surrogateescape")

refs = set()
for line in open(refs_path):
    repo, manifest, ref = (text(f) for f in line.rstrip("\n").split("|"))
    refs.add((repo, manifest, ref))

stored = set()
listed_snapshot = False
files = set()
for line in open(ls_path):
    node = json.loads(line)
    if node.get("struct_type") == "snapshot" and node.get("id") == snapshot:
        listed_snapshot = True
    if node.get("struct_type") != "node" or node.get("type") != "file":
        continue
    files.add(node["path"])
    m = BLOB_PATH.match(node["path"])
    if m and m.group(3).startswith(m.group(2)):
        stored.add(f"{m.group(1)}:{m.group(3)}")

absent = [f"/backup-staging/{db}.sqlite3" for db in dbs
          if f"/backup-staging/{db}.sqlite3" not in files]
if not listed_snapshot or absent:
    print("snapshot listing is incomplete: "
          + ("snapshot entry missing" if not listed_snapshot else "no " + ", ".join(absent)))
    sys.exit(1)

excused = set()
for n, line in enumerate(open(exceptions_path, encoding="utf-8", errors="surrogateescape"), 1):
    if not line.strip():
        continue
    try:
        e = json.loads(line)
        excused.add((e["repository"], e["manifest"], e["reference"]))
    except (ValueError, KeyError, TypeError):
        print(f"exceptions file line {n} is not a valid entry")
        sys.exit(1)

malformed = sorted(r for r in refs if not DIGEST.match(r[2]) and r not in excused)
missing = sorted({r[2] for r in refs if DIGEST.match(r[2])} - stored)
print(f"{len(refs)} references, {len(stored)} blob files in the snapshot, "
      f"{len(missing)} missing, {len(malformed)} malformed not in the exceptions file")
for d in missing:
    print(f"missing: {d}")
for repo, manifest, ref in malformed:
    print("malformed: " + json.dumps({"repository": repo, "manifest": manifest, "reference": ref}))
sys.exit(1 if missing or malformed else 0)
PY
) || {
  echo "$verdict" >&2
  fail "snapshot $snapshot check: $(head -n 6 <<<"$verdict")"
}
echo "$verdict"

# 7.
mkdir -p "$(dirname "$last_success_file")" ||
  fail "snapshot $snapshot verified but writing the success time failed"
tmp=$(mktemp "$last_success_file.XXXXXX") ||
  fail "snapshot $snapshot verified but writing the success time failed"
{ date +%s >"$tmp" && mv "$tmp" "$last_success_file"; } || {
  rm -f "$tmp"
  fail "snapshot $snapshot verified but writing the success time failed"
}
"$here/notify.sh" backup ok "snapshot $snapshot verified ($(head -n 1 <<<"$verdict"))" ||
  echo "backup.sh: backup verified but sending the ok notice failed" >&2
