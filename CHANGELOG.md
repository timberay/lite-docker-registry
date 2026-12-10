# Changelog

Release notes for each version are published on GitHub Releases. This file
collects the entries for the next release until it is tagged.

## Unreleased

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
- **Manifest body and config blob capped at 4 MiB each** — a larger manifest is
  rejected with `413 MANIFEST_INVALID`, a larger config blob with
  `400 MANIFEST_INVALID`, before anything is stored. Layer uploads are not capped.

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
