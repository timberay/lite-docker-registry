# Changelog

Release notes for each version are published on GitHub Releases. This file
keeps the entries of each release since `lite-docker-registry-v3.0.0`, newest
first. The 2.0.0 to 3.1.0 tags keep the `lite-docker-registry-` prefix; from 4.0.0 on
the prefix is `lite-registry-`. Entries for the next release collect under
`## Unreleased` until it is tagged.

## lite-registry-v4.0.1 — 2026-12-18

### Changes

- `manifests.config_digest` is indexed, so the orphaned-blob cleanup no longer scans
  the manifests table for every image config blob. The migration runs at boot
  (`db:prepare`); no upgrade action.

### Fixes

- On eligible anonymous reads, Basic authorization with both username and
  password empty is treated as absent. All other supplied `Authorization`
  headers are verified.
- `PUT /v2/<name>/manifests/<reference>` stores and returns manifests containing
  non-ASCII UTF-8 characters (for example in annotations) instead of failing with
  `500`; invalid UTF-8 bytes are rejected with `400 MANIFEST_INVALID`.
- The cleanup job removes temporary blob files left by forced termination during
  finalization once they are older than 24 hours. No upgrade action is required.
- Web repository deletion decrements blob reference counts and removes child
  rows in bulk within one transaction to reduce database lock duration.

## lite-registry-v4.0.0 — 2026-12-17

### ⚠️ Breaking changes

- **The project is renamed from `lite-docker-registry` to `lite-registry`** — with
  every runtime identifier: the Compose project and its volumes, the Kamal service,
  image and volume, the session cookie (`_lite_registry_session`), and the
  `script/ops` systemd units and host folders (`/etc/lite-registry`,
  `/var/lib/lite-registry`, `/usr/local/lib/lite-registry`). The repository is now
  `https://github.com/timberay/lite-registry`.
  **Upgrade action:** copy the data volume once before the first start, or the new
  version comes up with an empty registry (the old data is untouched). Every user
  signs in again once; personal access tokens keep working. Follow
  *Upgrading → From 3.x to 4.0.0* in [docs/INSTALL.md](docs/INSTALL.md).

### Changes

- **Global admin follows `REGISTRY_ADMIN_EMAIL` on every request**
  ([ADR-0009](docs/decisions/ADR-0009-admin-follows-registry-admin-email-on-every-check.md)).
  Admin (write to and delete any repository) used to be fixed at the user's
  first sign-in. Now the user's email is compared with the setting each time
  admin is checked, case-insensitively and without trimming whitespace. Once
  the app loads a new value (`docker compose up -d` or `./install.sh --no-build`
  on the Compose path, `kamal deploy` with Kamal; `docker compose restart` keeps
  the old value), the named user is admin and the previous admin is not, on the
  web and on PATs issued earlier, with no new sign-in. An
  unset value means no admin. The check fails closed: every sign-in identity
  linked to the account must carry the same address (an identity that moved to
  another address, leaving the account email stale, keeps the account from
  being admin), and if more than one account matches the setting ignoring
  case, no one is admin. Only ASCII letters are case-folded.
  Repository owner and member permissions do not change. The `users.admin`
  column is no longer read or written; no migration.
- `install.sh`, `.env.example` and the install guide no longer say the admin must
  sign in before the first push; the first pusher owns a new repository.

### Upgrade check

- The admin change does not break the documented interface: an install whose admin is
  the account named by `REGISTRY_ADMIN_EMAIL` sees no change. An account flagged
  admin by setting `users.admin` in the console is no longer admin unless its
  email matches the setting, and only one account can be admin. After editing
  `REGISTRY_ADMIN_EMAIL` in `.env`, recreate the container with
  `docker compose up -d` first; the commands below read the value of the
  running container. Before upgrading, list the flagged accounts and compare them with
  `REGISTRY_ADMIN_EMAIL` (on the Compose path:
  `docker compose exec app bin/rails runner 'puts User.where(admin: true).pluck(:email)'`),
  then set the variable to the account that should keep break-glass. Also
  check that exactly one account matches the setting ignoring case and that
  every identity of it carries the same address; otherwise there is no admin:
  `docker compose exec app bin/rails runner 'e = ENV.fetch("REGISTRY_ADMIN_EMAIL"); User.where("LOWER(email) = ?", e.downcase(:ascii)).each { |u| puts [u.email, u.primary_identity_id, u.identities.pluck(:email)].inspect }'`
  must print one line with a primary identity id and every address equal to
  the setting (ASCII case aside).

## lite-docker-registry-v3.1.0 — 2026-12-12

No upgrade action: there are no breaking changes, and no database migration,
setting, environment variable, API or status-code change.

### New

- **One JSON log line per reported unhandled exception** — every unhandled
  exception that Rails reports through its error reporter (a request error or an
  exception inside a job) writes `{"event":"app_error",…}` to the app log with the exception class and source, plus the request ID and job class when
  present. The exception message, headers and params are never written. A job
  that Solid Queue fails without such a report (for example when it prunes a dead
  worker process) leaves no app_error line; it is recorded in the failed-job records,
  which `error_watch.sh` checks separately.
- **Host operations tools in `script/ops`** — a webhook alert sender
  (`notify.sh`), a restic backup with a snapshot reference check (`backup.sh`),
  a disk, database growth and backup age monitor (`disk_monitor.sh`), an app
  error, failed job and GC age watcher (`error_watch.sh`), systemd timers with
  an install procedure (`script/ops/systemd/README.md`) and a restore drill
  (`restore_drill.sh`). They are optional, run only on the host and are not
  started by `./install.sh`. They passed local rehearsals only; the checks on a
  production server are still open.

### Changes

- The `415` hint for a manifest with attestations names
  `--provenance=false --sbom=false`, covers plain `docker build` on the
  containerd image store, and tells users of a builder that rejects these flags
  as unknown to leave them out. The response format is unchanged.
- `bin/ci` runs `shellcheck` on the `script/ops` shell scripts (development
  environment), and `docker_cli_test.sh` no longer reads the caller's Docker
  credentials.

## lite-docker-registry-v3.0.0 — 2026-12-10

Upgrading from 2.x: the upgrade actions below are collected as one checklist
under *Upgrading → From 2.x to 3.0.0* in [docs/INSTALL.md](docs/INSTALL.md).

### ⚠️ Breaking changes

- **`GET /v2/` always challenges a client without credentials** — it answers
  `401` + `WWW-Authenticate: Basic realm="Registry"` even with
  `REGISTRY_ANONYMOUS_PULL=true`, so `docker login` then `docker push` works with
  the default settings and `docker login` rejects a wrong password
  ([ADR-0004](docs/decisions/ADR-0004-challenge-registry-ping-for-docker-login.md)).
  **Upgrade action:** users who pull anonymously with Docker's legacy image store
  (overlay2) now get `no basic auth credentials`; they must `docker login` before
  pulling. Monitors that expect `GET /v2/` → `200` must expect `401`. Anonymous
  HTTP reads of the catalog, tags, manifests and blobs keep working.
- **Credentials sent to an anonymous read endpoint are verified** — an invalid
  token now gets `401` instead of being served anonymously.
- **`PUMA_THREADS` is no longer read** — `RAILS_MAX_THREADS` (default `16`) sets both
  the Puma threads and the database pool. Move an existing `PUMA_THREADS` value to
  `RAILS_MAX_THREADS` (see *Upgrading* in [docs/INSTALL.md](docs/INSTALL.md)).
- **Manifest body and config blob capped at 4 MiB each** — a manifest body over
  4 MiB is rejected with `413 MANIFEST_INVALID`, and a manifest whose config blob
  is over 4 MiB with `400 MANIFEST_INVALID`; the manifest is not stored. Layer
  uploads are not capped.
- **`DELETE /v2/<repo>/manifests/<tag>` deletes only that tag** — as the OCI
  distribution spec defines tag deletion; it records one `TagEvent` and judges
  only that tag's protection (`409 DENIED`). A digest reference still deletes the
  manifest and all its tags
  ([ADR-0007](docs/decisions/ADR-0007-tag-reference-delete-removes-only-the-tag.md)).
  **Upgrade action:** delete images by digest
  (`DELETE /v2/<repo>/manifests/sha256:…`, digest from the `Docker-Content-Digest`
  header). A manifest left without tags is collected after the 24-hour grace below.
- **Untagged manifests are kept for 24 hours** — GC deletes a manifest without
  tags only 24 hours after it lost its last tag (tag moved or deleted) or, for a
  digest-only push, after it was stored; a new `manifests.untagged_at` column
  records that time
  ([ADR-0006](docs/decisions/ADR-0006-untagged-manifest-gc-grace.md)).
  **Upgrade action:** none; the migration runs on boot with `db:prepare` and gives
  manifests that are already untagged the upgrade time, so they get the full grace.
  Disk space from a replaced image is reclaimed a day later than before.
- **Retention keeps recently pushed tags** — with `RETENTION_ENABLED=true`, a tag
  is deleted only when its own last push is also older than
  `RETENTION_DAYS_WITHOUT_PULL`; re-pushing a tag with the same digest refreshes
  that time ([ADR-0005](docs/decisions/ADR-0005-retention-judges-each-tag-on-its-push-time.md)).
  **Upgrade action:** none. A migration run on boot by `db:prepare` adds
  `tags.pushed_at` and sets it to the upgrade time for every existing tag, because
  earlier same-digest re-pushes were not recorded; retention therefore deletes no
  existing tag until one full `RETENTION_DAYS_WITHOUT_PULL` window after the
  upgrade. Tag `created_at`/`updated_at` and the tag order are unchanged.
- **Web UI read pages follow `REGISTRY_ANONYMOUS_PULL`** — with `false`, the
  repository list and detail, tag detail and tag history pages redirect anonymous
  visitors to sign in; with `true` (default) they stay public
  ([ADR-0008](docs/decisions/ADR-0008-web-read-pages-follow-anonymous-pull.md)).
  **Upgrade action:** installs with `REGISTRY_ANONYMOUS_PULL=false` need a Web UI
  sign-in to browse.

### Changes

- Thruster `HTTP_READ_TIMEOUT` and `HTTP_WRITE_TIMEOUT` are set to 900 seconds
  (the Thruster default was 30). The front proxies keep their own limits.
- Kamal: `config/deploy.yml` sets `proxy.response_timeout: 900`, so kamal-proxy
  waits up to 900 seconds (was 30) for the app's response headers before it
  answers `504`.
- Docker Compose rotates each service's log (`json-file`, `100m` x `5`).
- V2 write rate limit is keyed on the verified token; requests with missing or
  invalid credentials share the client-address budget.
- Anonymous manifest pulls no longer record a `PullEvent`; the pull count and
  last-pulled time still update, in one statement. Authenticated pulls record one
  `PullEvent`.
- Token `last_used_at` and a blob's access time (`updated_at`) are written at most
  every five minutes.
- Upload sessions expire after 24 hours without a new chunk (was 1 hour since
  start); the cleanup removes the session row together with its directory.
- Tag protection allows the first creation of a protected tag; replacing or
  deleting it is still refused with `409 DENIED`.

### Fixes

- A manifest that lists the same layer twice is stored instead of failing with
  `500` (database migration; it runs on boot).
- Re-uploading an existing blob succeeds instead of failing with `422`, and two
  first writes to a new repository no longer fail the loser with `422`.
- A manifest pushed by digest must match that digest; unsupported digest
  algorithms are rejected and never become tags.
- Direct blob `DELETE` refuses a blob used within the last hour (`409 DENIED`);
  a referenced blob still gets `409 BLOB_REFERENCED`.
- Registry manifest delete, orphan-manifest cleanup, Web UI tag delete and
  retention each run in one transaction: reference counts, audit rows, the
  delete and the repository size commit or roll back together. The registry,
  Web UI and retention deletes re-check tag protection inside it.
- A blob upload `PATCH` or `PUT` whose session the stale-upload cleanup removed
  mid-request gets `404 BLOB_UPLOAD_UNKNOWN` instead of `500`, and a manifest
  `DELETE` whose repository was deleted meanwhile gets `404 NAME_UNKNOWN`.
- Completing an upload that received no data stores a 0-byte blob instead of
  failing.
- An unknown tag protection policy in the Web UI repository form gets `422`
  instead of `500`.

### Security

- Config and layer digests inside a manifest must be `sha256:` + 64 hex or
  `sha512:` + 128 hex; anything else is rejected with `400 MANIFEST_INVALID`.
  A crafted digest such as `sha256:../../x` can no longer point the
  orphaned-blob GC at a file outside the storage root.
- Finishing a blob upload hashes the bytes while it copies them and stores the
  blob only when the digest matches, so a concurrent `PATCH` cannot land
  unverified bytes; an existing blob file is never overwritten.
