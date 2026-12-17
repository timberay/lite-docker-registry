# RT-05: Measure anonymous pulls and upload disk usage

Source: `docs/tasks/2026-12-17-runtime-issues-task.md` row RT-05; design:
`docs/designs/2026-12-17-runtime-issues-design.md` sections 5.5, 6 and 7.

## Goal

Measure the request sequence and failure point of anonymous pulls and the disk
usage during an upload, and fill the two corresponding rows in section 6 of the
design document. Do not change code.

The task document exempts RT-05 from the failing-test-first requirement.

## Scope

The only tracked file to change during execution is the design document, and
only its two RT-05 rows in section 6; leave the RT-04 row untouched. Keep all
scripts, configuration and evidence under the untracked `tmp/rt05/` directory.

Use Docker on the host. Run clients in `quay.io/podman/stable` and
`quay.io/skopeo/stable`, and capture and analyze traffic using
`nicolaka/netshoot` with `tcpdump` and `tshark`. Measure the default
`docker-compose.yml` configuration as one filesystem-wide increase, and a
separate configuration with the app's `/tmp` on a `1536m` tmpfs for per-location
values. Mark the Kamal front proxy location as unmeasured. The layer is exactly
1,000,000,000 bytes.

## Steps

1. Prepare four rerunnable scripts under `tmp/rt05/`, each using
   `set -euo pipefail`. Save each stage's output and evidence in files under
   `tmp/rt05/evidence/`. Docker commands may be used only inside these scripts.
   Execute exactly these four commands, in this order; approval covers only
   these command strings. If a script fails, fix it and rerun the same command.

   ```sh
   bash tmp/rt05/01-up.sh
   bash tmp/rt05/02-pull.sh
   bash tmp/rt05/03-disk.sh
   bash tmp/rt05/04-clean.sh
   ```

2. In `01-up.sh`, generate one random run id on the first execution, store it in
   `tmp/rt05/run-id`, and reuse it on every rerun. Derive every Compose project
   name from it (`rt05-<id>-pull`, `rt05-<id>-disk-default`,
   `rt05-<id>-disk-tmpfs`) and use dedicated volumes. Append each project name
   to `tmp/rt05/projects.txt` before its first `up`. A rerun of any script
   reuses the recorded names, so a project left by a failed run is never
   orphaned. Every script starts from an empty state for the projects it
   creates: `01-up.sh` first runs `down -v` on the pull project (a no-op when it
   does not exist) and only then checks the port and brings it up, so a rerun
   never meets a leftover server, user or token; `03-disk.sh` first runs
   `down -v` on the pull project and on both disk projects. `02-pull.sh`
   creates no project; it requires the pull project from `01-up.sh` to be up
   and stops with a clear message otherwise. Before starting, save container,
   image, volume and network lists and check whether `127.0.0.1:18085` is in
   use. Check available host and container memory and disk space. Extract
   `git archive HEAD` into a test copy under `tmp/rt05/` and build from that
   copy. Record the server commit. In the copy's `.env`, set:

   ```text
   REGISTRY_HOST=caddy:18085
   REGISTRY_ADMIN_EMAIL=rt05@example.test
   REGISTRY_ANONYMOUS_PULL=true
   RAILS_ASSUME_SSL=false
   RAILS_FORCE_SSL=false
   SECRET_KEY_BASE=<random 64 bytes represented in hexadecimal>
   ```

   Do not use the real `.env` or `RAILS_MASTER_KEY`; `--env-file` alone does
   not replace the Compose service's `env_file: .env`. Add a common override:

   ```yaml
   services:
     caddy:
       ports: !override ["127.0.0.1:18085:18085"]
       environment:
         REGISTRY_HOST: "http://caddy:18085"
   ```

   Use the copy as `S`, the test directory as `D`, and the project name as `P`:
   `docker compose -p "$P" --env-file "$S/.env" -f "$S/docker-compose.yml" -f "$D/common.yml" up -d --build --wait`.
   Confirm `/up` returns 200 and anonymous `/v2/` returns 401.

   Create a user, identity and personal access token with `bin/rails runner`
   inside the app:

   ```ruby
   u = User.create!(email: "rt05@example.test")
   i = u.identities.create!(provider: "google_oauth2", uid: "rt05", email: u.email)
   u.update!(primary_identity: i)
   raw = PersonalAccessToken.generate_raw
   i.personal_access_tokens.create!(name: "rt05", kind: "cli",
     token_digest: Digest::SHA256.hexdigest(raw),
     prefix: PersonalAccessToken.prefix_for(raw))
   puts raw
   ```

   Direct the raw token only to a mode `0600` file under `tmp/rt05/`; never
   print it to output or write it in documentation. Use the email and token
   for Basic authentication and confirm authenticated `/v2/` returns 200 before
   capture. Delete the token file in `04-clean.sh`.

   Create a small uncompressed tar layer and image config for the actual host
   architecture, with the uncompressed layer's SHA-256 in `rootfs.diff_ids`.
   Upload config and layer separately using authenticated
   `POST /v2/rt05/blobs/uploads/?digest=sha256:…`; publish a single-platform
   `application/vnd.oci.image.manifest.v1+json` manifest with actual sizes and
   hashes using `PUT /v2/rt05/manifests/seed`. Confirm 201 for each upload and
   publication and 200 for anonymous manifest retrieval.

3. In `02-pull.sh`, run a fresh `--rm --network "${P}_default"` container for
   each client. Mount only a read-only `/empty.json` containing `{"auths":{}}`;
   do not mount host credentials or storage. Set each image's entrypoint to the
   corresponding executable:

   ```sh
   podman --storage-driver=vfs pull --authfile=/empty.json --tls-verify=false caddy:18085/rt05:seed
   skopeo copy --src-authfile=/empty.json --src-tls-verify=false docker://caddy:18085/rt05:seed dir:/tmp/result
   ```

   Record client versions, image digests, exit codes and errors. Do not use
   `--src-no-creds`. If the Podman container cannot start due to permissions,
   retry with `--privileged` on that container alone and record it. If the client
   itself still cannot start, classify it as (라), record the cause and do not
   call it a server authentication defect.

   For each client, capture in a `nicolaka/netshoot` container sharing Caddy's
   network namespace with `tcpdump -i eth0 -nn -s0 -U -w - 'tcp port 18085'`.
   Save stdout to a separate `.pcap`, start the pull after capture is ready,
   stop capture with SIGINT afterward, and record packet loss. Do not capture
   authenticated uploads. Inspect with `tcpdump -nn -A -r` and extract fields
   in a separate analysis container:

   ```sh
   tshark -2 -r pull.pcap -d tcp.port==18085,http \
     -Y 'http.request || http.response' -T fields \
     -e frame.number -e tcp.stream -e http.request.method \
     -e http.request.uri -e http.authorization \
     -e http.request_in -e http.response.code
   ```

   Match responses to requests using `http.request_in`. Record authorization
   only as absent, `Basic Og==`, or other scheme; redact other values. Distinguish
   an initial encrypted attempt from a plaintext retry. Classify each client and
   version as (가) completed pull, (나) stopped at `GET /v2/` 401, (다) continued
   after that 401 and failed at a manifest or blob request with `Basic Og==` and
   401, or (라) another failure with the actual request sequence and failure
   point. A blank header alone is not sufficient for (다).

4. In `03-disk.sh`, use the app image's curl in a separate transfer container.
   Prepare the same layer for both runs:

   ```sh
   head -c 999998464 /dev/urandom > payload
   tar --format=ustar -b 1 -cf layer.tar payload
   wc -c layer.tar
   sha256sum layer.tar
   ```

   Confirm its exact size is 1,000,000,000 bytes. Use separate projects and
   empty dedicated volumes for the two configurations, and run them one after
   the other because they share `127.0.0.1:18085`: first bring the pull project
   from step 2 down (`down -v`), then for each configuration bring it up, take
   its measurement, and bring it down (`down -v`) before starting the next.
   Each project has an empty database, so after each `up` create the user,
   identity and token again with the same `bin/rails runner` code as in step 2
   (token to the mode `0600` file) and confirm authenticated `/v2/` returns 200
   before the transfer. For each, authenticate and send `POST /v2/rt05/blobs/uploads/` (202), then send the whole layer to
   its returned `Location` with `curl --limit-rate 32M -X PATCH -T layer.tar`
   (202), then `PUT ?digest=sha256:…` to the same location (201). Confirm blob
   `HEAD` returns 200 and the correct size, then publish config and manifest.

   In the app, determine the actual temporary path with
   `ruby -rtmpdir -e 'puts Dir.tmpdir'`, inspect `/proc/self/mountinfo`, and run
   `df -B1 --output=source,fstype,target,size,used,avail` on the actual temporary
   path and `/rails/storage`. On the host compare the app writable-layer path
   from `docker inspect` and volume mount path from `docker volume inspect`
   using `findmnt -T`; an `overlay` label alone does not establish physical
   separation. Record one filesystem-wide increase for the default configuration.
   For the separated configuration add:

   ```yaml
   services:
     app:
       tmpfs:
         - /tmp:size=1536m,mode=1777
   ```

   Recheck separation and writability. For each configuration, record a baseline
   immediately before transfer, then use one loop inside the app to record time
   and `df` used bytes every second until five seconds after finalization.
   Calculate peak minus baseline. Do not divide or add values for paths on the
   same filesystem, or add peaks from different times. Record per-location
   values only for distinct filesystems; otherwise mark them unmeasured. Record
   that peaks shorter than one second can be missed, and that other disk writes
   and concurrent production uploads cannot be isolated precisely.

5. In `04-clean.sh`, stop the test containers and run Compose `down -v --rmi local`
   with the same configuration arguments for every project listed in
   `tmp/rt05/projects.txt`, including projects left by failed runs. Remove individually
   only test images absent from the initial inventory and helper containers
   created by this run; do not use global cleanup. Save and compare the final
   output of `docker ps -a`, `docker volume ls`, `docker image ls -a --digests`,
   `docker network ls`, and `docker compose ls -a` with the initial inventory.
   Confirm no test containers, volumes or images remain. Delete the token, large
   payload and test copy; retain scripts and evidence under `tmp/rt05/`.

6. Fill the two RT-05 rows in design section 6 in Korean, matching the existing
   text. For anonymous pulls, record the date; each client's version and image
   digest, server commit and plaintext HTTP environment; the ordered number,
   method, path, authorization category, response code and failure point for
   each request; and the (가)–(라) classification per client and version. For
   (라), preserve the actual request sequence and failure point and cause.
   For disk usage, record the date, deployment configuration, filesystem for
   each location, layer bytes and one-second interval; baseline, peak and
   increase in bytes (one filesystem-wide value for default, per-location values
   for separated filesystems); and state that the Kamal proxy is unmeasured and
   peaks shorter than one second may be missed. If table cells become too long,
   add details under subheadings below the table.

## Verification

| Check or command | When | Expected result |
|---|---|---|
| Design section 6 | after recording | Both RT-05 rows have date, environment, results and classification. |
| Anonymous pull classifications | after recording | Each client and version is classified as (가), (나), (다), or (라); (라) preserves the request sequence and failure point. |
| Disk record | after recording | Deployment configuration, each location's filesystem, baseline, interval, peak and difference are recorded; unmeasured locations are marked `미측정`. |
| Filesystem accounting | after recording | Values for two paths on the same filesystem are neither divided into per-location values nor added; per-location values are recorded only on separate filesystems, otherwise `미측정`. |
| Resource inventory commands in `04-clean.sh` | after cleanup | No test containers, volumes or images remain. |
| `git diff --stat efbac5e` | at the end | Changes relative to `efbac5e` are limited to the design document and this instruction document. |
| `bin/ci` | at the end | Exit code 0. |

Report each command with its exit code.

## Out of scope

- Code changes.
- Deciding whether RT-06 proceeds; record results only.
- Measuring the Kamal configuration.
- Changing `docs/INSTALL.md` (RT-07).
- Committing or pushing.
