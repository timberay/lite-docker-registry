# RT-04: Measure concurrent requests during repository deletion

Source: `docs/tasks/2026-12-17-runtime-issues-task.md:6,20`; design:
`docs/designs/2026-12-17-runtime-issues-design.md` sections 5.4 and 6;
measurement method: `tmp/rt04/design-notes.md` sections 1–6. The owner supplied
the assumed sizes and the scope of the decision record.

## Task

Measure the latency and failures of manifest GET, manifest PUT and blob upload
requests while a repository is deleted through the web interface. Fill the
RT-04 row in design section 6 and add a `### RT-04 — ...` subsection with the
environment, numbers and limitations. Record evidence for the owner's decision;
do not make an implementation recommendation (task row RT-04; design sections
5.4 and 6; `tmp/rt04/design-notes.md` section 4).

Production database access is unavailable. Measure three assumed sizes: 1,000,
5,000 and 20,000 manifests, each with 10 layers. State in the record:
"production scale is unconfirmed; the sizes are assumed" (owner's instruction;
`tmp/rt04/design-notes.md` preamble).

The task document exempts the measurement portion of RT-04 from the
failing-test-first requirement; this task changes no code
(`docs/tasks/2026-12-17-runtime-issues-task.md:6`).

## Context

The existing development-machine observation is 5.3 seconds for one deletion
of 1,000 manifests with 10 layers each. Concurrent write latency and failures,
and production hardware and scale, were not measured. SQLite's five seconds is
a lock wait setting; the owner decides acceptable latency and whether to
implement batch deletion (design section 5.4; `tmp/rt04/design-notes.md`
section 4).

## Decisions

- Use a fresh `production` server and volume for each size, and compare writes
  to another repository before and during web deletion
  (`tmp/rt04/design-notes.md` preamble, sections 2–3, 6).
- The proposed production-mode login session method is an estimate. The
  implementation owner must first verify it: in a separate `bin/rails runner`,
  mock the test owner's Google response through OmniAuth with
  `email_verified=true`, and call `/auth/google_oauth2/callback` with
  `Rack::MockRequest` to obtain an encrypted session cookie containing
  `session[:user_id]`. If this cannot be confirmed, stop, clean up and report;
  do not repair it or substitute another method (`tmp/rt04/design-notes.md`
  section 2).
- The effects of the assumed blob sharing rate on cache efficiency and elapsed
  time, and the concern that association loading may sharply increase memory
  and time, are estimates and are not verified in advance
  (`tmp/rt04/design-notes.md` sections 1 and 5). Record memory in
  `resources.tsv` and elapsed time in `delete.tsv` during measurement. Record
  the assumed sharing rate (five common and five unique layer blobs per
  manifest) as a limitation. These sharing-rate and memory estimates are not themselves grounds for stopping; follow Step 6 for resource and time limits during measurement, while the preceding login-session check remains in effect. The
  measurement, load and limits are proposed rather
  than previously measured (`tmp/rt04/design-notes.md` preamble).
- Change only `docs/designs/2026-12-17-runtime-issues-design.md` among tracked
  files, specifically the RT-04 row and new subsection in section 6. Follow
  the existing Korean language and format. Leave section 5.4 and all other
  sections unchanged (design section 6; owner's instruction).

## Steps

1. Prepare scripts and evidence only under the git-ignored `tmp/rt04/`.
   `tmp/rt05/` is read-only. Docker and network operations are permitted only
   inside the three scripts. Execute exactly these commands in order, with no
   arguments or environment variables. Run cleanup on success or failure
   (`tmp/rt04/design-notes.md` section 6; owner's instruction):

   ```sh
   bash tmp/rt04/01-up.sh
   bash tmp/rt04/02-measure.sh
   bash tmp/rt04/04-clean.sh
   ```

2. In `01-up.sh`, prepare Docker Compose using a copy of the commit, a test
   `.env`, an available loopback port, a random dedicated project and dedicated
   volumes. Record initial inventories, environment and owned identifiers in
   `tmp/rt04/evidence/initial/`, `environment.txt` and `owned.tsv`. Do not use
   the real `.env` or `RAILS_MASTER_KEY`. Do not touch the owner's existing
   containers, images, volumes or networks; do not use global cleanup such as
   `docker system prune` (`tmp/rt04/design-notes.md` section 6).
3. In `02-measure.sh`, start, seed, measure and stop each size sequentially
   using the same image. Insert in batches with `insert_all!` from the
   container's `bin/rails runner`; check the data because creation callbacks
   are skipped. Use a repository owned by a user's primary identity, with one
   separate `repository_members` row and one unfinished `blob_uploads` row.
   For each manifest, create a unique body, digest, size and config digest;
   layers at positions 0–9; and one unique tag, creation `tag_events` row and
   authenticated lookup `pull_events` row. Set push, lookup and event times,
   `pull_count=1`, `untagged_at=NULL`, `tags_count` and `total_size` including
   duplicate layers. Assume five common and five unique layer blobs per
   manifest. Set each blob's `references_count` to its total layer rows and
   config-only blobs to 0. Deletion blob files are unnecessary
   (`tmp/rt04/design-notes.md` sections 1 and 6).
4. For each size, verify the proposed login session method before measurement.
   Obtain the session cookie as described in Decisions. With the temporary shared
   `SECRET_KEY_BASE`, send `GET /` through Caddy and check the owner email.
   Do not delete the target repository during this verification
   (`tmp/rt04/design-notes.md` section 2).
5. For each size, prepare the probe repository and verify the seed before the
   baseline. Use test email and personal access token with curl Basic authentication.
   Pre-register config and layer files and two manifests in `probe` in the same
   database. Send the following requests for 30 seconds before deletion and
   during deletion, staggered at one per second per type; record an unsent
   request if more than six of a type would be concurrent
   (`tmp/rt04/design-notes.md` section 3):

   - `GET /v2/probe/manifests/read`, expected 200; this also records a lookup.
   - `PUT /v2/probe/manifests/write`, expected 201, republishing a fixed body.
     For GET and PUT use `Accept` and `Content-Type` respectively as
     `application/vnd.oci.image.manifest.v1+json`.
   - `POST /v2/probe/blobs/uploads/?digest=…`, expected 201, with a different
     4,096-byte body and its digest each time.

   After the 30-second baseline without deletion, continue the load and send
   exactly one deletion request. Use the refreshed cookie and the
   request-forgery-prevention token from the meta tag as `X-CSRF-Token` for
   same-origin `DELETE /repositories/target`. After the deletion response,
   check the 302 destination `/` and removal of the target and child rows
   (`tmp/rt04/design-notes.md` section 2; design section 5.4).

   Record start time, monotonic elapsed time, status, error (`errors[].code`,
   general, or empty body) and request identifier. Count unexpected statuses,
   transport errors and durations over 15 seconds as failures, without retry.
   Include requests started between deletion send and response even if they
   finish later (`tmp/rt04/design-notes.md` sections 3–4).
6. Stop only the test project when 600 seconds have elapsed since deletion
   began or available memory is below 2 gigabytes. If the connection drops,
   do not resend; check logs and rows for deletion effects up to the limit. If
   unclear, mark the size `미완료`. Mark every stopped size `미완료` and retain
   results from smaller sizes. Do not generalize to production given differences
   in hardware, sharing rate, history and load. Caddy has no separate timeout;
   Thruster read and write timeouts are 900 seconds, and Puma's 10 seconds is
   socket write wait. Puma defaults to 2 workers × 16 threads
   (`tmp/rt04/design-notes.md` section 5; owner's instruction).
7. Save per-size `seed.tsv`, `requests.tsv`, `delete.tsv`, `resources.tsv`,
   `errors.log` and `summary.tsv` under `tmp/rt04/evidence/`. Generate summary
   files with the scripts; take every recorded number from evidence files,
   without hand calculation. Record date, commit, environment, deletion time
   in seconds and success for each size. For each request type and for both
   baseline and deletion, record sent, unsent and failure counts, failure
   rate, median and maximum successful latency in milliseconds, increase,
   and count of requests taking at least five seconds. Use request logs to
   distinguish locking, authentication, rate limiting and unknown causes.
   Record limitations and `미완료` where applicable. Fill only the RT-04 row
   and new subsection in design section 6, following the RT-05 record format
   (`tmp/rt04/design-notes.md` sections 4–6; owner's instruction).
8. In `04-clean.sh`, compare initial inventories and owned identifiers, remove
   only this run's dedicated resources, copy and secrets, and save final
   inventories and `cleanup-diff.txt`. Handle raw tokens and session cookies
   only in mode `0600` files; never print them or retain them in output,
   evidence or documents, and delete them during cleanup. Compare before and
   after inventories, including containers, images, volumes, networks and
   projects (`tmp/rt04/design-notes.md` section 6; owner's instruction).

## Verification

| Check or command | When | Expected result |
|---|---|---|
| Per-size seed evidence | Before each deletion | For each of 1,000, 5,000 and 20,000 manifests, row counts match the seed and each `references_count` equals the actual number of `Layer` rows. |
| Deletion response and database rows | After each deletion | Response is 302 to `/`; target repository and its `tags`, `manifests`, `layers`, `pull_events`, `tag_events`, `blob_uploads` and `repository_members` rows are gone. A stopped or unclear size is `미완료`. |
| Per-size `requests.tsv` and `summary.tsv` | After measurement | Request counts and summary values agree, including requests that finish after the deletion response. |
| Design section 6 and evidence files | After recording | Every recorded number matches `tmp/rt04/evidence/`; the RT-04 row and subsection contain the environment, results and limitations. |
| Initial and final inventories and `cleanup-diff.txt` | After cleanup | Before and after inventories match; no resources owned by this run remain. |
| `git diff --stat 87af1f6` | At the end | Only `docs/designs/2026-12-17-runtime-issues-design.md` appears. |
| `git status --short --untracked-files=all` | At the end | Only the design document and this instruction document appear. |
| `bin/ci` | At the end | Exit code 0. |

Report each command and exit code, evidence paths, cleanup results and any
unconfirmed or incomplete measurement with its reason.

## Out of scope

- Implementing batch deletion or changing code.
- Deciding whether to implement it or recording that decision in the design
  document; the owner decides after measurement and the decision is recorded
  separately afterward.
- Changing section 5.4, other design sections or the task table.
- Committing or pushing.
