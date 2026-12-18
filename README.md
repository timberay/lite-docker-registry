# Lite Registry

A self-hosted Docker Registry V2 server with a web management UI, built with Ruby on Rails 8. Designed for internal teams to store, manage, and serve build images used by Jenkins, Kubernetes, and CI/CD pipelines.

---

## Table of Contents

- [Overview](#overview)
- [Technology Stack](#technology-stack)
- [Prerequisites](#prerequisites)
- [Installation](#installation)
- [Configuration](#configuration)
- [Authentication](#authentication)
- [Development](#development)
- [Usage](#usage)
- [Web UI Features](#web-ui-features)
- [Docker Registry V2 API](#docker-registry-v2-api)
- [Service Layer (Internal)](#service-layer-internal)
- [Data Models](#data-models)
- [Background Jobs](#background-jobs)
- [Retention Policy](#retention-policy)
- [Garbage Collection](#garbage-collection)
- [Pull Tracking & Audit Log](#pull-tracking--audit-log)
- [Testing](#testing)
- [Deployment](#deployment)
- [Project Structure](#project-structure)
- [License](#license)

---

## Overview

Lite Registry exposes two surfaces on top of the same storage backend:

- **Docker CLI surface** — a Docker Registry V2-compliant API for `docker push` / `docker pull`, with chunked uploads, cross-repo blob mount, HEAD manifest, and pagination.
- **Web UI surface** — a Hotwire-powered management console to browse repositories, inspect manifests/layers/configs, edit metadata, enforce tag protection, and review audit logs.

Everything runs on a single Rails monolith with SQLite (Solid Cache/Queue/Cable), so there is no Redis, no Sidekiq, no external broker required.

### Top-level Features

- **Docker Registry V2 API** — full `docker push` / `docker pull` support with monolithic & chunked uploads, cross-repo blob mount, HEAD manifest, and Docker-spec-compliant error bodies.
- **Web UI** — browse repositories and tags, view image config (OS, arch, env, cmd), edit descriptions/maintainers, configure tag protection policies, copy pull commands, and review per-tag change history.
- **Pull Tracking** — per-manifest pull counts and last-pulled timestamp (surfaced in the UI), plus `PullEvent` audit rows (IP, user agent, tag name) for authenticated pulls, recorded for retention/analysis (not currently shown in the UI).
- **Tag Audit Log** — immutable `TagEvent` records for tag create/update/delete with previous and new digests, viewable on the tag history page.
- **Tag Protection** — four policy modes (`none` / `semver` / `all_except_latest` / `custom_regex`) enforced inside a row-locked transaction, with idempotent push support for CI retry safety.
- **Garbage Collection** — reference-counted blobs, orphan manifest cleanup, stale upload cleanup.
- **Retention Policy** — configurable auto-expiration of unused images based on pull activity; honors tag protection.
- **Dark Mode** — responsive TailwindCSS design with a Stimulus-powered light/dark toggle and FOUC prevention.

---

## Technology Stack

| Layer | Technology |
|-------|-----------|
| Framework | Ruby on Rails 8.1 |
| Language | Ruby 3.4 |
| Frontend | Hotwire (Turbo + Stimulus) |
| Styling | TailwindCSS |
| Database | SQLite3 |
| Cache | Solid Cache |
| Background Jobs | Solid Queue |
| Action Cable | Solid Cable |
| Blob Storage | Local filesystem (content-addressable) |
| Backend Tests | Minitest (Rails default) |
| E2E Tests | Playwright |
| Proxy (production) | Thruster in front of Puma |
| Deployment | Kamal 2 or Docker Compose |

---

## Prerequisites

- Ruby **3.4.8** (pinned in `.ruby-version`). Install via `rbenv`, `asdf`, or `mise` — any of them works as long as the version matches.
- Node.js 18+ and npm
- SQLite3

### PATH ordering (important)

Your version manager's shims directory **must come before `/usr/bin`** in `PATH`. Otherwise `/usr/bin/ruby` (typically 3.3.x on Ubuntu) wins and `bundle install` installs gems against the wrong ruby, producing a confusing `Bundler::GemNotFound` later.

```bash
# rbenv example — put this in ~/.zshrc / ~/.bashrc before any /usr-bin-leading PATH tweaks
export PATH="$HOME/.rbenv/shims:$PATH"
ruby -v   # => ruby 3.4.8
```

---

## Installation

Two ways to run Lite Registry: **as a service** via Docker Compose (recommended for
deploying it) or **as a development checkout**.

### Run as a service (Docker Compose + Caddy)

A self-contained stack — the Rails app plus a Caddy reverse proxy with automatic
HTTPS via Let's Encrypt. No external database, Redis, or registry required; all
state lives on one Docker volume. You need Docker Engine + Docker Compose v2,
`config/master.key`, and a DNS name pointing at the host (ports 80 + 443 open).

```bash
cp .env.example .env     # set REGISTRY_HOST and REGISTRY_ADMIN_EMAIL
./install.sh             # checks Docker, validates config, builds, boots, smoke-tests /up and /v2/
```

`install.sh` is idempotent and prints the go-live steps (DNS, Google OAuth,
sign-in and a Personal Access Token). See
**[docs/INSTALL.md](docs/INSTALL.md)** for the full guide: backup, internal CA,
troubleshooting, and the optional host backup and alert tools (`script/ops`,
not yet verified on a production server). For multi-server / zero-downtime deploys, use Kamal — see
[Deployment](#deployment).

**Upgrading from 2.x?** 3.0.0 has breaking changes. Follow the checklist under
*Upgrading → From 2.x to 3.0.0* in [docs/INSTALL.md](docs/INSTALL.md); the full
list of changes is in [CHANGELOG.md](CHANGELOG.md).

### Development setup

Run the idempotent setup script — it checks the bundle, prepares the database, and starts `bin/dev`:

```bash
bin/setup
```

Or do it by hand:

```bash
bundle install
npm install
bin/rails db:prepare
```

Additional dev commands are documented in [`docs/standards/TOOLS.md`](docs/standards/TOOLS.md).

---

## Configuration

For the Docker Compose install these are set in `.env` (template:
[`.env.example`](.env.example)); for other deployments they are plain environment
variables. TLS, OAuth, and admin-bootstrap details are in [docs/INSTALL.md](docs/INSTALL.md).

| Variable | Default | Description |
|----------|---------|-------------|
| `RAILS_MASTER_KEY` | _(required)_ | Decrypts `config/credentials.yml.enc` (Google OAuth + `secret_key_base`). `install.sh` fills it from `config/master.key`. |
| `STORAGE_PATH` | `storage/registry` | Blob storage root directory |
| `REGISTRY_HOST` | `localhost:3000` | Hostname shown in `docker pull` commands in the UI |
| `SENDFILE_HEADER` | _(none)_ | `X-Accel-Redirect` (Nginx) or `X-Sendfile` (Apache) for zero-copy blob downloads |
| `RAILS_MAX_THREADS` | `16` | Puma threads per worker and database connection pool (one shared value; increase for concurrent pulls). Replaces `PUMA_THREADS`, which is no longer read. |
| `PUMA_WORKERS` | `2` | Puma worker count |
| `RETENTION_ENABLED` | `false` | Master switch for retention policy |
| `RETENTION_DAYS_WITHOUT_PULL` | `90` | Days without a pull before a manifest is eligible for expiration; a tag is deleted only if it was also last pushed longer ago than this |
| `RETENTION_MIN_PULL_COUNT` | `5` | Manifests with fewer total pulls than this are eligible |
| `RETENTION_PROTECT_LATEST` | `true` | Never auto-delete the `latest` tag |
| `REGISTRY_ADMIN_EMAIL` | _(none)_ | Email of the break-glass admin, checked on every request (web and PAT); changing it moves admin rights without a new sign-in ([ADR-0009](docs/decisions/ADR-0009-admin-follows-registry-admin-email-on-every-check.md)) |
| `REGISTRY_ANONYMOUS_PULL` | `true` | Allow reads (GET/HEAD of the catalog, tag lists, manifests and blobs under `/v2/`) without a token. Defaults to `true` for internal/trusted-network use; set `false` to require a token on pulls and a Web UI sign-in to browse repositories, tags and tag history. The `GET /v2/` ping always asks for credentials, so Docker with the legacy image store needs `docker login` even to pull ([ADR-0010](docs/decisions/ADR-0010-empty-basic-credentials-for-anonymous-pulls.md)). |
| `REGISTRY_ALLOWED_EMAIL_DOMAINS` | _(none)_ | Comma-separated email domains allowed to sign in via OAuth (e.g. `timberay.com,example.org`). Empty (default) allows any verified email; set it to restrict sign-up to your organization. |
| `RAILS_ASSUME_SSL` | `false` | Trust `X-Forwarded-Proto` from a TLS-terminating proxy (Caddy/Nginx). Set `true` when behind one. |
| `RAILS_FORCE_SSL` | `false` | Redirect HTTP→HTTPS, send HSTS, and mark cookies Secure. Set `true` behind a proxy (with `RAILS_ASSUME_SSL=true`). |

---

## Authentication

Lite Registry has two authentication surfaces:

- **Web UI sign-in** — Google OAuth 2.
- **Docker CLI push/pull** — Personal Access Tokens over HTTP Basic on the V2 API. Pull can be opened to anonymous traffic via a flag.

### Web UI (Google OAuth 2)

1. Create a Google Cloud OAuth Client (Web application type) at https://console.cloud.google.com/apis/credentials
2. Set redirect URI: `https://<your-host>/auth/google_oauth2/callback`
3. Store client id/secret: `bin/rails credentials:edit --environment <env>`
   ```yaml
   google_oauth:
     client_id: "xxx.apps.googleusercontent.com"
     client_secret: "GOCSPX-..."
   ```
4. Set `REGISTRY_ADMIN_EMAIL=<your-email>`. The user with that email is admin; it is checked on every request, so changing the value grants or revokes admin without a new sign-in once the app reloads it: `docker compose up -d` on the Compose path (`docker compose restart` keeps the old value), `kamal deploy` with Kamal. The check fails closed: there is no admin if that account also has a sign-in identity on another address, has no primary identity, or another account has the same email in different case (details in [ADR-0009](docs/decisions/ADR-0009-admin-follows-registry-admin-email-on-every-check.md)).
5. _(optional)_ Restrict sign-up to your organization with `REGISTRY_ALLOWED_EMAIL_DOMAINS=timberay.com,example.org`. Only verified emails on those domains may sign in; an empty value (default) allows any verified Google account.

> **Allowlist scope & limits**
> - Gates **new sign-ins only**. Access already granted before you tighten the allowlist is not re-checked on every request:
>   - **Personal Access Tokens** (the write/push surface) — after changing the policy, run `bin/rails registry:revoke_disallowed_pats` to revoke active tokens whose owner is no longer on an allowed domain. This is the one action to take on a policy change.
>   - **Browser sessions** are cookie-based (no server-side store), so they cannot be selectively revoked; a removed user's session simply lapses when the cookie expires or they sign out. With `REGISTRY_ANONYMOUS_PULL=true` (default) web browsing is open anyway; with `false` it needs a signed-in session. Any write action still goes through repo ownership + a valid PAT.
> - Domains are matched ASCII/punycode and case-insensitively (a single trailing dot is ignored). Provide already-encoded punycode for non-ASCII domains; Unicode IDNA normalization is not performed.
> - A value that is set but contains no valid domains (e.g. `,`) fails closed at boot rather than silently allowing everyone.

### Docker CLI (Personal Access Tokens)

V2 write endpoints (`PUT` / `POST` / `DELETE` under `/v2/`) require HTTP Basic auth with a Personal Access Token. Pull endpoints (`GET` / `HEAD` of the catalog, tag lists, manifests and blobs) are anonymous when `REGISTRY_ANONYMOUS_PULL=true`; otherwise they also require a token. On eligible anonymous reads, a Basic `Authorization` header with both username and password empty is treated as absent. All other supplied `Authorization` headers are verified, so an invalid or revoked token gets `401` even on an anonymous endpoint. The version ping `GET /v2/` always answers `401` to a request without credentials; Docker with the legacy (overlay2) image store pings it first, so that client must `docker login` even to pull ([ADR-0010](docs/decisions/ADR-0010-empty-basic-credentials-for-anonymous-pulls.md)).

**Issue a token:**

1. Sign in to the Web UI.
2. Click **Tokens** in the top nav (or visit `/settings/tokens`).
3. Fill in a name (e.g. `laptop`), pick a kind (`cli` for rotation, `ci` for no expiration), and optionally set expires-in-days (blank = never).
4. Click **Generate token**. The raw token (`oprk_...`) is shown exactly once via a one-shot flash banner — copy it now. It is stored as a SHA-256 digest and cannot be recovered.

**Use a token:**

```bash
docker login <registry-host> -u <your-email> -p oprk_...
docker push <registry-host>/myimage:v1
```

The challenge is Docker V2 Basic scheme: the server emits `WWW-Authenticate: Basic realm="Registry"` on an unauthenticated `GET /v2/` ping or write, and `docker login` sends `Authorization: Basic base64(email:oprk_...)` on the retry.

**Revoke a token:** on `/settings/tokens`, click **Revoke** on the row. Subsequent requests with that token immediately return 401.

**`TagEvent.actor` records the real email** for every authenticated push / delete (V2 API and Web UI). Retention-policy auto-deletions record `"retention-policy"`.

### Rate Limiting

`rack-attack` throttles write paths on `/v2/*` `POST` / `PUT` / `PATCH` / `DELETE` at **`REGISTRY_V2_WRITE_LIMIT` requests per minute (default `600`)**. The budget belongs to the Personal Access Token the request verifies, so pushers behind one shared address do not share it; requests with missing or invalid credentials share one budget per client address (keep the app behind the front proxy, see [docs/INSTALL.md](docs/INSTALL.md)). Pull paths (`GET` / `HEAD`) are not throttled. Exceeded requests return `429` with `Retry-After: 60` and a Docker-spec-compliant `TOO_MANY_REQUESTS` error body.

---

## Development

```bash
bin/dev
```

Starts the Rails server on http://localhost:3000 with the TailwindCSS watcher.

### Running E2E tests with the right Ruby

Playwright spawns a Rails process, so it must inherit a `PATH` where the rbenv (or asdf / mise) shims come first. If your shell doesn't already do this, prefix the command:

```bash
PATH="$HOME/.rbenv/shims:$PATH" npx playwright test
```

---

## Usage

### Push and Pull Images

```bash
# Authenticate once per host (see Authentication → Docker CLI for token issuance)
docker login localhost:3000 -u <your-email> -p oprk_...

# Tag and push (push requires auth)
docker tag myimage:v1 localhost:3000/myimage:v1
docker push localhost:3000/myimage:v1

# Pull (reuses the login; Docker with the legacy image store needs it even when REGISTRY_ANONYMOUS_PULL=true)
docker pull localhost:3000/myimage:v1
```

> **Note:** For HTTP registries (non-TLS), add `"insecure-registries": ["localhost:3000"]` to `/etc/docker/daemon.json` and restart Docker. See the in-app Help page for Kubernetes/containerd setup.

### Web UI

- **http://localhost:3000** — repository list with real-time search and sort
- **Repository detail** — tag table, pull counts, pull-command copy button, metadata editor, tag protection configuration
- **Tag detail** — manifest info, image config (JSON), layer list, history link
- **Tag history** — timestamped audit log of create/update/delete events with previous/new digests
- **Help page** — Docker daemon, Kubernetes, and Nginx configuration guides

### Registry V2 API Examples

```bash
# Version check
curl http://localhost:3000/v2/

# List repositories (paginated via ?n=&last=)
curl http://localhost:3000/v2/_catalog

# List tags
curl http://localhost:3000/v2/myimage/tags/list

# Get manifest
curl -H "Accept: application/vnd.docker.distribution.manifest.v2+json" \
     http://localhost:3000/v2/myimage/manifests/v1
```

### Supported Image Formats

This registry accepts **single-platform V2 Schema 2** manifests in either Docker (`application/vnd.docker.distribution.manifest.v2+json`) or OCI (`application/vnd.oci.image.manifest.v1+json`) flavor. Multi-architecture manifest lists / image indexes are rejected with `415 Unsupported Media Type`. Build images with `--platform linux/amd64` (or the target architecture) and `--provenance=false --sbom=false` before pushing, for example `docker build --platform linux/amd64 --provenance=false --sbom=false -t <image> .`. Build attestations turn even a single-platform image into an image index, which is rejected the same way. Plain `docker build` attaches them on Docker with the containerd image store (the default for new Docker Engine 29 installs), and `docker buildx build --push` attaches them when it pushes straight to the registry with a builder such as the docker-container driver; `--provenance=false --sbom=false` leaves them out in both cases. If `docker build` rejects these flags as unknown (the legacy builder with `DOCKER_BUILDKIT=0`, or a Docker CLI before 23.0), it adds no attestations, so leave the flags out.

---

## Web UI Features

The repository list and detail, tag detail and tag history pages are public when `REGISTRY_ANONYMOUS_PULL=true` (default) and redirect an anonymous visitor to sign in when it is `false`. The Help and sign-in pages are always public.

### Repository Index (`GET /`)

- Responsive card grid (1 column on mobile, 2 on tablet, 3 on desktop).
- **Real-time search** over name, description, and maintainer. A Stimulus `search_controller` debounces input by 300 ms and updates a `turbo_frame_tag "repositories"` without a full page reload.
- **Sort options**: Recent (default), Name (A–Z), Size (descending), Pulls (sum of `manifest.pull_count` across all tags).
- Cards show: name, description, maintainer, tag count badge, total size (human-readable).

### Repository Detail (`GET /repositories/:name`)

- Collapsible **metadata editor** for:
  - `description` (textarea)
  - `maintainer` (text)
  - `tag_protection_policy` — `none` / `semver` / `all_except_latest` / `custom_regex`
  - `tag_protection_pattern` — regex input, shown conditionally by the `tag_protection_controller` Stimulus controller when the policy is `custom_regex`; validated as a real Ruby regex.
- **Docker pull command** with a one-click copy button (Stimulus `clipboard_controller`, 2-second "Copied!" feedback).
- **Tags table** — desktop CSS Grid (7 columns: tag name, digest, size, arch/os, pulls, updated, actions); mobile card stack.
  - Protected tags show a 🔒 badge with the policy name and disable the delete button.
  - Delete button triggers a native confirm dialog via `turbo_confirm`.
- **Delete repository** button — cascades to all tags/manifests after confirmation.

### Tag Detail (`GET /repositories/:name/tags/:tag_name`)

- Tag header: full name, short digest (12 chars), size, architecture/OS, pull count.
- **Layers section** listing every layer in `position` order with its digest (one-click copy of the full `sha256:` value) and size (desktop grid / mobile cards).
- **Docker Config section** — pretty-printed JSON extracted from the config blob (`manifest.docker_config`).
- **Docker pull command** with copy button.
- Delete button disabled for protected tags.

### Tag History (`GET /repositories/:name/tags/:tag_name/history`)

- All `TagEvent` rows for this tag, ordered by `occurred_at DESC`.
- Each row renders: color-coded action badge (create = green, update = amber, delete = red), timestamp, `previous_digest` and `new_digest` (short format), and the `actor` field.

### Personal Access Tokens (`GET /settings/tokens`)

- Scoped to the signed-in user's primary identity — never lists tokens belonging to other users.
- **Create form**: name (required, unique per identity), kind (`cli` / `ci`), expires-in-days (blank for never).
- On successful create, the raw `oprk_...` token is shown exactly once via a one-shot flash banner. Only the SHA-256 digest is persisted.
- **Existing tokens table** with columns Name / Kind / Prefix / Expires / Last used / Status. The Prefix column shows the first 12 characters of the raw token (e.g., `oprk_xY9aBz2`) so users can identify which token is on which machine without seeing the full secret. Status is `Active`, `Revoked` (red), or `Expired` (grey). Last used is written at most every five minutes.
- **Revoke** button (turbo-confirmed) on each active row — sets `revoked_at`, preserving the row for audit.
- Visible via the **Tokens** link in the top nav when signed in; hidden when signed out.

### Help Page (`GET /help`)

- Static guide covering Docker daemon `insecure-registries` config, HTTP vs HTTPS choice, Personal Access Token generation, the sign-in → token → `docker login` walkthrough, push/pull examples, Kubernetes/containerd mirror configuration, and an Nginx TLS reverse-proxy snippet.
- Explicit warning about single-platform Docker V2 Schema 2 support.
- The V2 API's 401 response body includes `detail.help_url = /help`, so `docker login` failures surface a direct pointer to this page.

### Global UI

- Top bar: Lite Registry logo, Help link, **dark mode toggle** (`theme_controller`, localStorage-backed, respects `prefers-color-scheme`, FOUC-prevented by an inline script in the layout).
- Flash messages (alert / notice) rendered above content.
- Health check endpoint: `GET /up` (Rails 8 built-in).

---

## Docker Registry V2 API

All V2 responses include `Docker-Distribution-API-Version: registry/2.0`. Errors follow the Docker spec:

```json
{ "errors": [{ "code": "BLOB_UNKNOWN", "message": "...", "detail": {} }] }
```

Error mapping in `V2::BaseController#rescue_from`:

| Exception | HTTP | Code |
|-----------|------|------|
| `Registry::BlobUnknown` | 404 | `BLOB_UNKNOWN` |
| `Registry::BlobUploadUnknown` | 404 | `BLOB_UPLOAD_UNKNOWN` |
| `Registry::ManifestUnknown` | 404 | `MANIFEST_UNKNOWN` |
| `Registry::ManifestInvalid` | 400 | `MANIFEST_INVALID` |
| `Registry::NameUnknown` | 404 | `NAME_UNKNOWN` |
| `Registry::DigestMismatch` | 400 | `DIGEST_INVALID` |
| `Registry::Unsupported` | 415 | `UNSUPPORTED` |
| `Registry::TagProtected` | 409 | `DENIED` |
| `Registry::BlobInGracePeriod` | 409 | `DENIED` (blob used within the last hour) |
| `Registry::ManifestTooLarge` | 413 | `MANIFEST_INVALID` (manifest body over 4 MiB) |
| `Auth::Unauthenticated` / `Auth::PatInvalid` | 401 | `UNAUTHORIZED` + `WWW-Authenticate: Basic realm="Registry"`. The response body's `detail.help_url` points at `/help` for self-service token setup. |
| `Rack::Attack::Throttled` | 429 | `TOO_MANY_REQUESTS` + `Retry-After: 60` |

### Endpoints

| Method | Path | Controller | Purpose |
|--------|------|-----------|---------|
| `GET` | `/v2/` | `v2/base#index` | Version ping; `401` + challenge without credentials |
| `GET` | `/v2/_catalog` | `v2/catalog#index` | Repository list, paginated (`n`, `last`, `Link` header) |
| `GET` | `/v2/:name/tags/list` | `v2/tags#index` | Tag list, paginated (supports `:ns/:name` namespaced repos) |
| `GET`/`HEAD` | `/v2/:name/manifests/:reference` | `v2/manifests#show` | Fetch manifest by tag or digest |
| `PUT` | `/v2/:name/manifests/:reference` | `v2/manifests#update` | Push manifest |
| `DELETE` | `/v2/:name/manifests/:reference` | `v2/manifests#destroy` | By digest: delete the manifest and all its tags. By tag: delete only that tag (the manifest stays until GC collects it untagged) |
| `GET`/`HEAD` | `/v2/:name/blobs/:digest` | `v2/blobs#show` | Stream blob via `send_file` (supports `SENDFILE_HEADER`) |
| `DELETE` | `/v2/:name/blobs/:digest` | `v2/blobs#destroy` | Delete an unreferenced blob unused for an hour (else `409 BLOB_REFERENCED` / `409 DENIED`) |
| `POST` | `/v2/:name/blobs/uploads` | `v2/blob_uploads#create` | Start upload / monolithic / cross-repo mount |
| `PATCH` | `/v2/:name/blobs/uploads/:uuid` | `v2/blob_uploads#update` | Append chunk (updates `Range` header) |
| `PUT` | `/v2/:name/blobs/uploads/:uuid` | `v2/blob_uploads#complete` | Finalize with digest verification |
| `DELETE` | `/v2/:name/blobs/uploads/:uuid` | `v2/blob_uploads#destroy` | Cancel upload session |

Pagination for catalog and tag listing: `?n=100&last=<cursor>`, clamped to 1–1000, with a `Link: </v2/...>; rel="next"` header when more pages exist.

Repository names support at most two segments (`name` or `namespace/name`). Names with three or more segments (e.g., `org/team/app`) are not supported.

### Three Upload Modes

1. **Blob mount** (cross-repo blob reuse) — `POST /v2/<repo>/blobs/uploads?mount=<digest>&from=<source_repo>`. If `<source_repo>` references the blob and both the blob record and its file exist, the server returns `201` with a `Location` header and no data is transferred (`references_count` is counted later, by the manifest push); otherwise it starts a normal upload session.
2. **Monolithic upload** — `POST /v2/<repo>/blobs/uploads?digest=<digest>` with the entire blob as the body. The server verifies the digest and creates the `Blob` in a single request.
3. **Chunked upload** — `POST` to start (returns a `uuid` and `Location`), `PATCH` repeatedly to append chunks, `PUT ?digest=<digest>` to finalize. Each `PATCH` response advances the `Range: 0-<byte_offset-1>` header.

### Manifest Push Pipeline (`PUT /v2/:name/manifests/:ref`)

Orchestrated by `ManifestProcessor#call(repo_name, reference, content_type, payload)`:

1. Accept single-platform Docker (`application/vnd.docker.distribution.manifest.v2+json`) or OCI (`application/vnd.oci.image.manifest.v1+json`) image manifests; reject anything else (multi-arch manifest lists / image indexes → `415`).
2. Read at most 4 MiB of the body (a larger manifest → `413 MANIFEST_INVALID` before anything is stored); validate JSON and `schemaVersion == 2`.
3. Verify the config blob and every layer blob exist in the blob store; a config blob over 4 MiB → `400 MANIFEST_INVALID`.
4. Compute the manifest digest (SHA-256 of the payload). A digest reference must be `sha256:` and match it (`400 DIGEST_INVALID`).
5. **Row-lock** on the `Repository` (`repository.with_lock`) and call `repository.enforce_tag_protection!(tag_name, new_digest:)`:
   - Protected tag name, no such tag yet → allowed (first creation).
   - Protected tag + different digest → `Registry::TagProtected` (409).
   - Protected tag + **same** digest → allowed (idempotent, CI-retry-safe).
6. Upsert the `Manifest` keyed on `digest` within the repository, parse config JSON to extract `architecture`, `os`, and the nested `config` object (stored in `docker_config`).
7. Replace `Layer` rows (one per layer entry in order; the same blob may appear twice); increment `blob.references_count` for each.
8. Attach the tag, emitting a `TagEvent` (`action: "create"` or `"update"`, with previous/new digests).
9. Recompute `repository.total_size` as the sum of all layer blob sizes.

### Pull Side Effects (`GET /v2/:name/manifests/:ref`)

On every successful pull (HEAD does **not** count):

- Increment `manifest.pull_count` and update `manifest.last_pulled_at` in one statement.
- For an authenticated pull only, insert a `PullEvent` with `tag_name` (nil if pulled by digest), `user_agent`, `remote_ip`, and `occurred_at`. Anonymous pulls record no `PullEvent`.

---

## Service Layer (Internal)

Located in `app/services/`.

| Service | Responsibility |
|---------|----------------|
| `DigestCalculator` | SHA-256 computation (`compute`) and verification (`verify!`). Streams IO in 64 KB chunks; raises `Registry::DigestMismatch` on mismatch. |
| `BlobStore` | Content-addressable filesystem storage at `<STORAGE_PATH>/blobs/<alg>/<shard>/<hex>` (shard = first two hex chars). Atomic writes via temp file + rename. Methods: `get`, `put`, `exists?`, `delete`, `size`, `create_upload`, `append_upload`, `upload_size`, `finalize_upload`, `cancel_upload`, `cleanup_stale_uploads(max_age:)`. |
| `ManifestProcessor` | Push orchestration — validation, digest computation, row-locked tag protection enforcement, manifest/layer/tag persistence, `total_size` recompute. |

---

## Data Models

All models live in `app/models/`.

| Model | Purpose / Notable Columns |
|-------|---------------------------|
| `Repository` | `name` (unique, may contain `/`), `description`, `maintainer`, `tag_protection_policy`, `tag_protection_pattern`, `tags_count` (counter cache), `total_size`. Exposes `tag_protected?(name)` and `enforce_tag_protection!(name, new_digest:, existing_tag:)`. |
| `Manifest` | `digest` (unique per repository), `media_type`, `payload`, `size`, `config_digest`, `architecture`, `os`, `docker_config`, `pull_count`, `last_pulled_at`. |
| `Tag` | `(repository_id, name)` unique. `belongs_to :repository, counter_cache: true` and `belongs_to :manifest`. `to_param` returns `name` for URL routing. |
| `Blob` | `digest` (unique), `size`, `content_type`, `references_count`. When `references_count` reaches 0, the blob is GC-eligible once unused for an hour (`Blob::GRACE_PERIOD`). |
| `Layer` | Join table between `Manifest` and `Blob` with `position` (0-based). Unique on `(manifest_id, position)`; the same blob may appear at two positions. |
| `BlobUpload` | Tracks chunked upload sessions: `uuid`, `byte_offset`, `repository_id`. |
| `PullEvent` | Immutable pull audit row, written for authenticated pulls only: `manifest_id`, `tag_name` (nil for digest pulls), `user_agent`, `remote_ip`, `occurred_at`. Pruned after 90 days. |
| `TagEvent` | Immutable tag audit row: `action` (`create` / `update` / `delete`), `previous_digest`, `new_digest`, `actor`, `occurred_at`. `actor` holds the signed-in user's email for V2 API and Web UI changes, `"retention-policy"` for automatic expirations, and `"anonymous"` for legacy rows predating PAT auth. Retained indefinitely. |

---

## Background Jobs

Managed by Solid Queue. Recurring schedules live in `config/recurring.yml`.

| Job | Schedule | Purpose |
|-----|----------|---------|
| `CleanupOrphanedBlobsJob` | Every 30 min | (1) Delete unreferenced `Blob` rows unused for an hour, re-checking references and the grace on the reloaded row; (2) destroy manifests with no attached tags once they have been untagged for 24 hours (`Manifest::UNTAGGED_GRACE_PERIOD`, counted from `untagged_at`), each in one transaction with its blob ref decrements and the repository size; (3) remove upload sessions idle for 24 hours (`BlobStore::UPLOAD_TTL`), directory and row; (4) remove blob temporary files (`blobs/*/*/*.tmp`) older than 24 hours (`BlobStore::UPLOAD_TTL`), which a forced stop during upload finalization can leave behind. |
| `EnforceRetentionPolicyJob` | Daily 3 AM | Runs only when `RETENTION_ENABLED=true`. Finds manifests where `last_pulled_at < now − RETENTION_DAYS_WITHOUT_PULL` (or NULL) **and** `pull_count < RETENTION_MIN_PULL_COUNT`, and among their tags only those last pushed before the same threshold (`tags.pushed_at`). Skips `latest` if `RETENTION_PROTECT_LATEST=true`. Skips any tag where `repository.tag_protected?` is true. Deletes each remaining tag with its `TagEvent(action: "delete", actor: "retention-policy")` in one transaction under the repository lock, re-checking the push time and protection there. |
| `PruneOldEventsJob` | Daily 4 AM | Batch-deletes `PullEvent` rows with `occurred_at < 90.days.ago`. |
| `clear_solid_queue_finished_jobs` | Hourly at :12 | Clears finished Solid Queue jobs in batches. |

---

## Retention Policy

Retention is **opt-in** and governed by four environment variables:

- `RETENTION_ENABLED` — master switch (default `false`).
- `RETENTION_DAYS_WITHOUT_PULL` — age threshold (default `90`).
- `RETENTION_MIN_PULL_COUNT` — minimum lifetime pulls to keep (default `5`).
- `RETENTION_PROTECT_LATEST` — always keep `latest` (default `true`).

A manifest is a candidate for expiration only if **both** `last_pulled_at < threshold` (or NULL) **and** `pull_count < min_pull_count` hold. Of a candidate's tags, only those whose own last push is older than the threshold are deleted: a tag's push time (`tags.pushed_at`) is set when it is created or moved, and refreshed when the same digest is pushed to it again. Tags that existed before the upgrade to 3.0.0 start at the upgrade time. A tag pushed inside the window is kept even on a manifest with an old pull history.

**Interaction with tag protection:** the retention job additionally calls `repository.tag_protected?(tag.name)` and skips protected tags. Retention cannot override explicit protection policies.

---

## Garbage Collection

Blob storage uses reference counting:

- `Blob.references_count` is incremented by `ManifestProcessor` when creating layers.
- It is decremented by `RepositoriesController#destroy`, `V2::ManifestsController#destroy`, and `CleanupOrphanedBlobsJob#cleanup_orphaned_manifests` (which detects manifests that lost all tags).
- When `references_count` reaches 0, the blob becomes eligible for deletion once it has been unused for an hour (`Blob::GRACE_PERIOD`; upload, mount, HEAD and GET refresh `updated_at`, at most every five minutes for ordinary access, so the grace left after an access can be 55 minutes). `CleanupOrphanedBlobsJob` reloads the row and re-checks references and the grace before deleting. This narrows, but does not close, the race with a concurrent push or mount: there is no lock, so a reference or mount that lands after the last check and before the file delete can still lose the blob.
- A direct `DELETE /v2/:name/blobs/:digest` applies the same rules: `409 BLOB_REFERENCED` while a manifest references the blob, `409 DENIED` within the grace. The same unlocked race after its last check applies.

Web UI tag deletion and a registry `DELETE /v2/:name/manifests/<tag>` only destroy the `Tag` row — the corresponding `Manifest` is left for the orphan sweep. A manifest without tags is kept for 24 hours (`Manifest::UNTAGGED_GRACE_PERIOD`) counted from `manifests.untagged_at`: the time its last tag was deleted or moved to another manifest, or, for a manifest pushed by digest only, the time it was stored. The sweep re-checks the tags and the grace under the repository lock. Within the grace the manifest can still be pulled by digest and re-tagged by pushing it again. To delete an image right away, delete it by digest.

Other sweeps handled by the same job: upload sessions with no new chunk for 24 hours (or none since the session started), directory and `BlobUpload` row together; and blob temporary files (`blobs/*/*/*.tmp`) older than 24 hours, which a forced stop during upload finalization can leave behind.

---

## Pull Tracking & Audit Log

Two independent event streams are recorded by the system:

**`PullEvent` — per-pull observability.** Emitted on every authenticated `GET /v2/:name/manifests/:ref`; anonymous pulls only update `pull_count` and `last_pulled_at`. Captures `user_agent`, `remote_ip`, `tag_name` (nil if pulled by digest), `occurred_at`, plus the associated `manifest_id` and `repository_id`. Pruned after 90 days by `PruneOldEventsJob`.

**`TagEvent` — immutable change log.** Emitted by `ManifestProcessor` (create/update), `V2::ManifestsController#destroy` (delete: one per attached tag for a digest reference, one for a tag reference), `TagsController#destroy` (Web UI delete), and `EnforceRetentionPolicyJob` (delete, actor `"retention-policy"`); each delete writes its row in the same transaction as the delete. The `actor` column records the signed-in user's email for authenticated V2 / Web UI changes, `"retention-policy"` for auto-expirations, and `"anonymous"` for legacy rows. Surfaced in the Web UI on the tag history page via the `TagEvent#display_actor` helper (which wraps system actors in angle brackets, e.g. `<system: retention-policy>`). Not auto-pruned.

---

## Testing

```bash
# Minitest (backend + integration)
bin/rails test

# Playwright E2E
npx playwright test

# Docker CLI integration (requires a running server + Docker)
test/integration/docker_cli_test.sh
```

---

## Deployment

### Docker Compose (single host)

The recommended single-server path — Rails app + Caddy auto-HTTPS, one command.
See [Installation → Run as a service](#installation) and the full guide in
**[docs/INSTALL.md](docs/INSTALL.md)**.

### Kamal 2 (multi-server / zero-downtime)

```bash
kamal setup
kamal deploy
```

### Nginx Reverse Proxy

For production with TLS, place Nginx in front with:

```nginx
client_max_body_size 0;
proxy_request_buffering off;
```

This lets Docker stream large blob uploads without buffering them to disk on the proxy. See the in-app Help page for a complete configuration example, including `X-Accel-Redirect` wiring so `SENDFILE_HEADER` can deliver blobs directly from disk.

---

## Project Structure

```
app/
├── components/                       # ViewComponent UI primitives
│   ├── badge_component.rb            # Status badges (info/success/warning/danger)
│   ├── button_component.rb           # Primary/secondary/danger buttons with heroicons
│   ├── card_component.rb             # Rounded container with optional header slot
│   ├── digest_component.rb           # Short sha256 digest with click-to-copy
│   ├── input_component.rb            # Text/search inputs
│   ├── select_component.rb           # Dropdown selects
│   └── textarea_component.rb         # Multi-line text inputs
├── controllers/
│   ├── repositories_controller.rb    # Web UI CRUD
│   ├── tags_controller.rb            # Tag detail, history, delete
│   ├── help_controller.rb            # Setup guide page
│   └── v2/                           # Docker Registry V2 API
│       ├── base_controller.rb        # Error mapping, API version header
│       ├── blob_uploads_controller.rb
│       ├── blobs_controller.rb
│       ├── catalog_controller.rb
│       ├── manifests_controller.rb
│       └── tags_controller.rb
├── models/                           # ActiveRecord models
│   ├── repository.rb, manifest.rb, tag.rb, blob.rb, layer.rb
│   └── blob_upload.rb, tag_event.rb, pull_event.rb
├── services/
│   ├── blob_store.rb                 # Content-addressable filesystem storage
│   ├── digest_calculator.rb          # SHA-256 computation and verification
│   └── manifest_processor.rb         # Manifest validation, metadata extraction
├── jobs/
│   ├── cleanup_orphaned_blobs_job.rb
│   ├── enforce_retention_policy_job.rb
│   └── prune_old_events_job.rb
├── javascript/controllers/
│   ├── search_controller.js          # Debounced Turbo Frame search
│   ├── clipboard_controller.js       # Copy docker pull command
│   ├── theme_controller.js           # Dark mode toggle + localStorage
│   └── tag_protection_controller.js  # Conditional regex input visibility
└── views/
    ├── repositories/                 # Index, show, card partial
    ├── tags/                         # Show, history
    └── help/                         # Setup guide

config/
├── routes.rb                         # Web UI + V2 API routes
└── recurring.yml                     # Solid Queue recurring schedules
```

---

## License

This project is licensed under the MIT License.
