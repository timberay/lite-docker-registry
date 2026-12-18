# Installing Lite Registry (Docker Compose + Caddy)

This is the single-host distribution: one Docker Compose stack — the Rails app
plus a Caddy reverse proxy that terminates TLS with automatic HTTPS. Everything
durable (4 SQLite databases, Active Storage, content-addressed blobs) lives on
one named volume. No external database, Redis, or registry is required.

For multi-server / zero-downtime deploys, use Kamal instead
(`config/deploy.yml`); see [`PRE_SERVER_REGISTRATION_TODO.md`](PRE_SERVER_REGISTRATION_TODO.md).

## Prerequisites

- A Linux host with **Docker Engine** + **Docker Compose v2** (`docker compose version`).
- **`config/master.key`** present in the checkout — it decrypts
  `config/credentials.yml.enc` (Google OAuth client + `secret_key_base`). The
  installer copies it into `.env` for you. Without it the app boots but every
  login fails. If you don't have it, the deploying developer does; or regenerate
  per `PRE_SERVER_REGISTRATION_TODO.md` (B4/B7).
- A **DNS name** for the registry (`REGISTRY_HOST`) whose A/AAAA record points at
  this host, with inbound **TCP 80 and 443** open. Caddy needs both to issue and
  renew the Let's Encrypt certificate. (Internal-only without public DNS? See
  [Internal CA](#internal-only-no-public-dns) below.)
- A **Google OAuth 2.0 client** (Web application) — used for web sign-in.

## Quick start

```bash
git clone https://github.com/timberay/lite-registry.git
cd lite-registry
cp .env.example .env          # the installer also does this if .env is absent
$EDITOR .env                  # set REGISTRY_HOST and REGISTRY_ADMIN_EMAIL
./install.sh
```

`install.sh` is idempotent: it checks Docker, fills `RAILS_MASTER_KEY` from
`config/master.key`, validates the required settings, builds the image, starts
the stack, waits for health, and smoke-tests `/up` and `/v2/`. Re-run it any
time; `./install.sh --down` stops the stack but keeps your data volume.

## Configure `.env`

| Variable | Required | Notes |
|---|---|---|
| `RAILS_MASTER_KEY` | yes | Auto-filled from `config/master.key`; set by hand only if absent. |
| `REGISTRY_HOST` | yes | Registry FQDN, no scheme (e.g. `registry.example.com`). Used in every docker command and for the TLS cert. |
| `REGISTRY_ADMIN_EMAIL` | yes | Google account of the break-glass admin. Admin is checked against this value on every request, so changing it moves admin rights without a new sign-in once the container is recreated with `docker compose up -d` or `./install.sh --no-build` (`docker compose restart` keeps the old value). No one is admin if that account also has an identity on another address, has no primary identity, or another account has the same email in different case ([ADR-0009](decisions/ADR-0009-admin-follows-registry-admin-email-on-every-check.md)). |
| `RAILS_ASSUME_SSL` / `RAILS_FORCE_SSL` | yes (Caddy) | Keep both `true` behind Caddy. Both `false` only for plain-HTTP-no-proxy. |
| `REGISTRY_ALLOWED_EMAIL_DOMAINS` | no | Comma-separated sign-up allowlist. Empty = any Google-verified email. |
| `REGISTRY_ANONYMOUS_PULL` | no | `true` (default) allows reads (catalog, tags, manifests, blobs) without a token and Web UI browsing without sign-in; `false` requires a PAT and a sign-in to browse. `GET /v2/` always answers `401` without credentials, so Docker with the legacy image store must `docker login` even to pull. |

`.env` is gitignored — it holds your master key; never commit it.

## Go-live steps (in order)

The installer can't do these for you, and **order matters**:

1. **DNS + firewall.** Point `REGISTRY_HOST` at this host; open 80 + 443. Watch
   the cert issue: `docker compose logs -f caddy`.
2. **Google OAuth console.** In GCP → APIs & Services → Credentials, on your
   OAuth client add:
   - Authorized redirect URI: `https://<REGISTRY_HOST>/auth/google_oauth2/callback`
   - Authorized JavaScript origin: `https://<REGISTRY_HOST>`

   Put the client id/secret into Rails credentials (`bin/rails credentials:edit`,
   under `google_oauth:`) — done once by the developer who holds the master key;
   a mismatched redirect URI gives `redirect_uri_mismatch`.
3. **Sign in.** Have `REGISTRY_ADMIN_EMAIL` open
   `https://<REGISTRY_HOST>/sign_in` and sign in with Google. The admin does not
   have to sign in before anyone pushes: the first push to a new repository makes
   the pusher its owner.
4. **Create a token and log in.** At `https://<REGISTRY_HOST>/settings/tokens`
   create a Personal Access Token (`oprk_…`), then from any client:

   ```bash
   docker login <REGISTRY_HOST> -u <ADMIN_EMAIL> -p <oprk_token>
   docker tag alpine:latest <REGISTRY_HOST>/alpine:1 && docker push <REGISTRY_HOST>/alpine:1
   docker pull <REGISTRY_HOST>/alpine:1
   ```

> **Single-platform only.** Build images with `--platform linux/amd64` (or your
> target arch) and `--provenance=false --sbom=false`. Multi-arch manifest lists /
> OCI image indexes are rejected with `415` by design, and build attestations turn
> even a single-platform image into an image index: plain `docker build` attaches
> them on Docker with the containerd image store (the default for new Docker
> Engine 29 installs), as does `docker buildx build --push` with a builder such as
> the docker-container driver. If `docker build` rejects these flags as unknown
> (the legacy builder with `DOCKER_BUILDKIT=0`, or a Docker CLI before 23.0), it
> adds no attestations, so leave the flags out.

## Operations

```bash
docker compose ps                 # status
docker compose logs -f app        # app logs   (GC/retention run inside Puma)
docker compose logs -f caddy      # TLS / proxy logs
./install.sh --no-build           # restart without rebuilding
./install.sh --down               # stop; keeps the data volume
```

Docker rotates each service's log (`json-file`, `100m` x `5` files, set in
`docker-compose.yml`), so each service keeps at most about 500 MB of logs on disk.

Every unhandled exception that Rails reports through its error reporter (a request
error or an exception inside a job) also writes one JSON line with `"event":"app_error"` to the app log, with the exception
class and, when present, the request ID and job class, but never the exception
message. A job that Solid Queue fails without such a report (for example when it
prunes a dead worker process) leaves no app_error line; `error_watch.sh` finds it in the failed-job records. Optional host tools for backup, disk and error alerts are in
`script/ops`; install their timers with `script/ops/systemd/README.md`. The
restore drill (`script/ops/restore_drill.sh`) is run by hand and is not part of
that install; its usage is in the script's header comment and in section 4.6 of
`docs/research/2026-12-11-ops-05-backup-monitoring-plan.md`. The tools passed
local rehearsals only, and their production-server checks are still open.

### Puma threads and database pool

`RAILS_MAX_THREADS` (default `16`) is the only setting for both the Puma threads
per worker and the database connection pool, so the two always match. Set it in
`.env` (Compose) or under `env.clear` in `config/deploy.yml` (Kamal).

### Transfer timeouts

The image sets Thruster's `HTTP_READ_TIMEOUT=900` and `HTTP_WRITE_TIMEOUT=900`
(seconds; Thruster 0.1.17 defaults to 30). The read timeout bounds how long one
request may take to arrive, headers and body (a layer upload). The write timeout
bounds how long one response may take to send (a layer download). With the
30-second default a large layer on a slow link is cut off mid-transfer. Within 900
seconds a 1 GiB layer needs at least about 1.14 MiB/s; at 2 MiB/s it takes 512
seconds.

To change them, set the variables in `.env` (Compose) or under `env.clear` in
`config/deploy.yml` (Kamal); runtime values override the image.

Measured locally on 2026-12-10 with this repository's image (Thruster 0.1.17,
Puma 7.2.4) and `curl --limit-rate`; method and log lines are in
`docs/research/2026-12-10-transfer-timeout-measurement.md`.

**Compose (Caddy 2.11.9):** Caddy streams both ways and adds no timeout, so
Thruster's 900 seconds bound each transfer. An 870-second upload and an
874-second download completed; a 983-second upload was cut at 900 seconds
(`502`), and a 971-second download at about 900 (the client saw the end at 907).
Very slow downloads are cut much sooner: Puma closes a connection it cannot write
to for 10 seconds (fixed in Puma's code, not configurable), and on this path Puma
writes at the client's pace. At 100-113 KiB/s downloads were cut after 45-68
seconds, and after 62 seconds with Puma reached directly. At 270 KiB/s and faster
no download was cut this way (200 KiB/s ran 150 seconds without a cut).

**Kamal (kamal-proxy v0.9.0, the version Kamal 2.10.1 installs):**
`config/deploy.yml` sets `proxy.response_timeout: 900`. This is how long
kamal-proxy waits for the app's response headers after it has forwarded the whole
request; at the 30-second default a response that took 45 seconds to start was
answered `504` at 30 seconds, and at 900 it completed. It does not bound the
transfer itself. Kamal turns on kamal-proxy request and response buffering with no
size limit: kamal-proxy reads a whole upload from the client before it forwards
it, and a whole download from the app before it sends any of it, keeping bodies
over 1 MB in temporary files inside the kamal-proxy container. Thruster and Puma
see every transfer at local speed, so neither Thruster's 900 seconds nor Puma's
10-second write limit applies to a slow client. A 983-second upload and a
983-second download (100 KiB/s) both completed, before and after the change. Keep
free disk space on the server for the largest layers in flight, and expect a
download to start only after kamal-proxy has read the whole layer from the app.
See [Disk space during uploads](#disk-space-during-uploads) below.

### Disk space during uploads

Puma receives large request bodies in a temporary file in the app container's
temporary directory (the path Ruby's `Dir.tmpdir` returns, which was `/tmp` in both
measured setups and may differ if configured). The app appends the body to the upload
session file `uploads/<uuid>/data` in the data volume and copies that file to a blob
temporary file in the data volume during finalization. Kamal also buffers large
request bodies in temporary files inside the kamal-proxy container. Disk usage in
the Kamal setup was not measured.

Measured on 2026-12-18 with Docker Compose behind Caddy, uploading one
1,000,000,000-byte layer in each setup and sampling filesystem usage every second.
The peak increases from the pre-upload baseline were as follows.

- In the **default setup**, the app container's `/tmp` and the data volume share a
  host filesystem. Total usage increased by 1,923,321,856 bytes (about 1.92 times
  the layer size).
- In the **separated setup**, `/tmp` is on its own `tmpfs` filesystem. Usage
  increased by 1,000,001,536 bytes (about 1.00 times the layer size) on `/tmp` and
  1,872,003,072 bytes (about 1.87 times the layer size) on the data volume
  filesystem. Consider the two peaks separately, as they occurred at different times.

Peaks shorter than one second may have been missed. Only one upload was measured at
a time, so concurrent upload usage was not measured. The effect of other host
writes could not be separated. See `docs/designs/2026-12-17-runtime-issues-design.md`,
section 6, for the measurements.

### Write rate limit

V2 writes are limited to `REGISTRY_V2_WRITE_LIMIT` requests per minute (default
`600`) per verified token; requests with missing or invalid credentials share
one budget per client address. Keep the app behind the front proxy (Caddy in
Compose, which is the only service that publishes ports). If Thruster is exposed
directly, a client-set `X-Forwarded-For` becomes the client address, and a client
that changes it on every request escapes the per-address budget.

### Data & backup

All state is on the `lite-registry_lite_registry_storage` Docker volume
(`/rails/storage` in the container): `production*.sqlite3` ×4, Active Storage,
and `registry/blobs`. **The install turns on no automatic off-host backup** — set
one up (it's blocker B18 in `PRE_SERVER_REGISTRATION_TODO.md`):

- SQLite: copy with the online backup API, never `cp` a live WAL DB —
  `sqlite3 production.sqlite3 ".backup '/dest/production.sqlite3'"` (×4). Copy the
  DBs before the blobs.
- Blobs: `rsync`/`aws s3 sync` of `registry/blobs`. Uploads can keep running (a
  published blob is never overwritten), but a delete or GC during the copy can
  remove a blob the DB copy still references. Either keep deletes and GC from
  running for the whole copy (stop the app), take DBs and blobs from one
  point-in-time snapshot, or check afterwards that every blob the main DB copy
  references (layers and `manifests.config_digest`) is in the blob copy, and treat
  a missing one as a failed backup.
- The optional `script/ops/backup.sh` takes the last route (DBs first; it fails
  and alerts on a missing referenced blob). It is one of the host tools under
  [Operations](#operations): rehearsed locally, not yet verified on a production
  server.
- **Restore needs the matching `master.key`** — back it up separately, or a
  restored volume can't decrypt OAuth credentials. Rehearse a restore before you
  rely on it.

### Upgrading

4.0.0 moves the data to a new volume, so an install older than 4.0.0 copies its data
once instead of running the two commands below. On a 1.x or 2.x install, first read
*From 2.x to 3.0.0* below and change any setting it names (for example
`PUMA_THREADS`). Then upgrade once: a 2.x or 3.x install follows
*From 3.x to 4.0.0*; a 1.x (`open-repo`) install runs the data copy under *From 1.x*.

From 4.0.0 on, an update is:

```bash
git pull
./install.sh         # rebuilds the image; db:prepare runs on boot (idempotent)
```

#### From 3.x to 4.0.0

4.0.0 renames the project from `lite-docker-registry` to `lite-registry`; the full
list of changes, with the `REGISTRY_ADMIN_EMAIL` check to run before `git pull`, is in
[CHANGELOG.md](../CHANGELOG.md). The Compose project name is part of every volume
name, so the new version does not see the old volumes:

| Old volume | New volume | Action |
|---|---|---|
| `lite-docker-registry_lite_docker_registry_storage` | `lite-registry_lite_registry_storage` | copy once (below) |
| `lite-docker-registry_caddy_data` (certificates) | `lite-registry_caddy_data` | none, or copy for `tls internal` (below) |
| `lite-docker-registry_caddy_config` | `lite-registry_caddy_config` | none |

**Starting 4.0.0 without the copy brings up an empty registry**: no repositories,
users or tokens. The old data is untouched on the old volume. The copy needs free
disk space for a second set of the data. These commands replace the ones at the top
of *Upgrading*:

```bash
git pull
docker compose -p lite-docker-registry down   # stop the old stack; its volumes are kept
docker compose up --no-start                  # create the new, empty volumes
docker run --rm \
  -v lite-docker-registry_lite_docker_registry_storage:/from:ro \
  -v lite-registry_lite_registry_storage:/to \
  alpine cp -a /from/. /to/ &&
./install.sh                                  # runs only when the copy succeeded
```

**Copy failed (for example, the disk filled up)?** The new volume holds a partial
copy. Free the space, run `docker compose down` and
`docker volume rm lite-registry_lite_registry_storage`, then run the commands above
again from the third one on.

**Already started 4.0.0 without the copy?** Do not copy over the databases it
created. Run `docker compose down` and
`docker volume rm lite-registry_lite_registry_storage` first (this deletes anything
pushed to the empty registry), then run the commands above from the second one on.

**Certificates.** Caddy starts with an empty `caddy_data` volume and gets a new Let's
Encrypt certificate, which needs DNS and ports 80 and 443 as on the first install.
With `tls internal`, the local CA is on that volume too: before `./install.sh`, copy
`lite-docker-registry_caddy_data` to `lite-registry_caddy_data` the same way, or
trust the new root CA on every client host.

**Sign-in.** Every user signs in again once (the session cookie name changed).
Personal access tokens (`oprk_…`) keep working, so Docker clients need no change.

**Installed the timers in `script/ops/systemd`?** Remove the old units as root,
before you stop the old stack, and move the settings and the state:

```bash
systemctl disable --now lite-docker-registry-{backup,disk-monitor,error-watch}.timer
systemctl stop lite-docker-registry-{backup,disk-monitor,error-watch}.service
rm /etc/systemd/system/lite-docker-registry-{backup,disk-monitor,error-watch}.{service,timer}
systemctl daemon-reload
systemctl reset-failed 'lite-docker-registry-*'
rm -r /usr/local/lib/lite-docker-registry
mv /etc/lite-docker-registry /etc/lite-registry
mv /var/lib/lite-docker-registry /var/lib/lite-registry
```

In `/etc/lite-registry/ops.env`, set `APP_CONTAINER_FILTER` to
`name=^lite-registry-app-1$` (Compose) or `label=service=lite_registry` (Kamal) and correct every path that holds the old
folder or volume name (`RESTIC_PASSWORD_FILE`, `STORAGE_DIR`). Leave
`RESTIC_REPOSITORY` and the password as they are: the backups stay in the same
repository. Once the new stack runs, install the `lite-registry-*` units with the *Install* steps of
[`script/ops/systemd/README.md`](../script/ops/systemd/README.md), without step 4.
`restic forget` groups snapshots by path, so it keeps the snapshots of the old volume
as a separate group; remove those by hand when you no longer need them.

**Existing checkouts.** GitHub redirects the old repository URL, but point the
checkout at the new one:

```bash
git remote set-url origin https://github.com/timberay/lite-registry.git
```

**Deploy with Kamal?** `service`, `image` and the volume in `config/deploy.yml` are
renamed too (`lite_docker_registry_storage` → `lite_registry_storage`). Run
`kamal app stop` from the old checkout, copy the volume on the server with the same
`docker run` command and these two names, then deploy the new version. This path has
not been rehearsed.

Remove the old volumes only after the new stack checks out.

#### From 3.0.x to 3.1.0

3.1.0 has no breaking change and needs no setting, environment variable or migration
step of its own. Upgrade a 3.0.x install with *From 3.x to 4.0.0* above.

#### From 2.x to 3.0.0

3.0.0 is a major release with breaking changes; the full list is in
[CHANGELOG.md](../CHANGELOG.md). Apply each item that matches your install.
The database migrations (`tags.pushed_at`, `manifests.untagged_at`, the layer
index) run on boot with `db:prepare` and need no action.

**Pulled anonymously with `docker pull` before?** `GET /v2/` now always answers
`401` to a client without credentials ([ADR-0004](decisions/ADR-0004-challenge-registry-ping-for-docker-login.md)). Docker with the legacy
(overlay2) image store stops an anonymous pull at `no basic auth credentials`, even
with `REGISTRY_ANONYMOUS_PULL=true`: those users must `docker login` once per
host. Anonymous HTTP reads (`curl`, the catalog and tag lists) keep working. Update
any monitor that expects `GET /v2/` → `200` to expect `401`.

**Clients with a stale or revoked token saved?** On eligible anonymous reads,
a Basic `Authorization` header with both username and password empty is treated
as absent. All other supplied `Authorization` headers are verified, so stale
or revoked tokens get `401` even on an anonymous read endpoint. Run `docker login`
again with a valid token. Removing the saved credentials does not help Docker with the
legacy image store: an unauthenticated `GET /v2/` returns `401` (see above).
The other anonymous read endpoints (catalog, tags, manifests, blobs) stay
allowed without credentials when `REGISTRY_ANONYMOUS_PULL=true`.

**Deleted images with `DELETE /v2/<repo>/manifests/<tag>` before?** That call
now removes only the named tag ([ADR-0007](decisions/ADR-0007-tag-reference-delete-removes-only-the-tag.md)).
To delete an image, delete it by digest (`DELETE /v2/<repo>/manifests/sha256:…`;
the digest is in the `Docker-Content-Digest` header of a manifest `GET`/`HEAD`).

**Untagged manifests** are now kept for 24 hours after they lose their last tag
([ADR-0006](decisions/ADR-0006-untagged-manifest-gc-grace.md)). The `untagged_at`
migration runs on boot with `db:prepare`; every manifest that is already
untagged gets the upgrade time, so GC first collects those 24 hours after the
upgrade. Expect disk usage to drop later than before after a tag moves.

**Run with `RETENTION_ENABLED=true`?** Retention now also needs a tag's own
last push to be older than `RETENTION_DAYS_WITHOUT_PULL`
([ADR-0005](decisions/ADR-0005-retention-judges-each-tag-on-its-push-time.md)).
Earlier releases did not record a same-digest re-push, so the upgrade migration
adds `tags.pushed_at` and sets it to the upgrade time for every existing tag: no
existing tag is expired until one full window after the upgrade. Tag
timestamps shown in the Web UI and the tag order are unchanged.

**Run with `REGISTRY_ANONYMOUS_PULL=false`?** The Web UI repository and tag
pages now need a sign-in too ([ADR-0008](decisions/ADR-0008-web-read-pages-follow-anonymous-pull.md));
links shared with people who cannot sign in stop working. With `true`
(default) nothing changes.

**Push manifests or config blobs larger than 4 MiB?** Such a manifest is now
rejected before it is stored: a manifest body over 4 MiB with
`413 MANIFEST_INVALID`, a manifest whose config blob is over 4 MiB with
`400 MANIFEST_INVALID`. Layer uploads are not capped.

**Set `PUMA_THREADS` before?** It is no longer read; Puma ignores it and takes
its thread count from `RAILS_MAX_THREADS` (default 16). Move the value to `RAILS_MAX_THREADS` (`.env` for Compose,
`env.clear` in `config/deploy.yml` for Kamal), which now sets both the thread
count and the database pool. Without either variable nothing changes except the
pool, which grows from 5 to 16 to match the threads.

**Rolling back to 2.x?** Once a manifest that lists the same layer
twice is stored, the layer-index migration cannot be reverted; delete those
manifests first. The new `tags.pushed_at` and `manifests.untagged_at` columns can
stay: the earlier release ignores them, and `pushed_at` has a database default
for the tags it creates.

#### From 1.x (`open-repo`)

1.x was called `open-repo`, so its data sits on the `open-repo_open_repo_storage`
volume. After the *From 2.x to 3.0.0* setting checks, copy it straight to the
`lite-registry` volume once; this replaces the commands at the top of *Upgrading*
and the copy under *From 3.x to 4.0.0*:

```bash
git pull
docker compose -p open-repo down      # stop the old stack; its volumes are kept
docker compose up --no-start          # create the new, empty volumes
docker run --rm \
  -v open-repo_open_repo_storage:/from:ro \
  -v lite-registry_lite_registry_storage:/to \
  alpine cp -a /from/. /to/
./install.sh
```

Caddy issues a fresh certificate, and every user signs in again once (the
session cookie name changed). Personal access tokens (`oprk_…`) keep working.
Remove the old volume only after the new stack checks out.

### Internal-only (no public DNS)

Auto-HTTPS via Let's Encrypt needs public DNS. For an internal network, edit
`Caddyfile` to use Caddy's local CA and trust its root on the client hosts:

```caddyfile
{$REGISTRY_HOST} {
    tls internal
    reverse_proxy app:80
}
```

or point `tls` at your corporate certificate:
`tls /etc/caddy/cert.pem /etc/caddy/key.pem` (mount them into the caddy service).

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `docker login` → `http: server gave HTTP response to HTTPS client` | TLS not up yet (cert still issuing) or `REGISTRY_HOST` ≠ the cert's name. |
| Cert never issues | DNS not pointing here, or 80/443 blocked (ACME HTTP-01 needs 80). |
| Every login fails | `RAILS_MASTER_KEY` wrong/empty, or `google_oauth` not in credentials / redirect URI mismatch. |
| `app` unhealthy | `docker compose logs app` — usually a bad master key or a full disk. |
