# RT-02: Clean up stale blob temporary files

Source: `docs/tasks/2026-12-17-runtime-issues-task.md` row RT-02 and common
completion criteria; design: `docs/designs/2026-12-17-runtime-issues-design.md`
sections 5.2 and 7.

## Task

Remove stale temporary files left by a forced termination during blob
finalization. Change only `app/services/blob_store.rb`,
`app/jobs/cleanup_orphaned_blobs_job.rb`, `test/services/blob_store_test.rb`,
`test/jobs/cleanup_orphaned_blobs_job_test.rb`, and `CHANGELOG.md`.

## Context

`BlobStore::UPLOAD_TTL` is 24 hours (`app/services/blob_store.rb:6`).
`BlobStore#put` writes a temporary file beside the target blob, verifies the
digest, publishes with `File.link`, and removes the temporary file in `ensure`
(`app/services/blob_store.rb:34-57`). A forced termination can leave that file
behind. `CleanupOrphanedBlobsJob#perform` currently runs orphaned blob,
orphaned manifest, and stale upload session cleanup in that order
(`app/jobs/cleanup_orphaned_blobs_job.rb:6-10`).

## Decisions

- Add the public method `cleanup_stale_temp_files(max_age: UPLOAD_TTL)` directly
  after `cleanup_stale_uploads` and before `private` in `BlobStore`.
- Consider only regular files matching `blobs/*/*/*.tmp` under the storage root.
  Delete a file only when its modification time is strictly earlier than
  `max_age.ago`; a file exactly at the boundary remains, as with
  `cleanup_stale_uploads`.
- Return the number of files deleted as an `Integer`, or 0 when the `blobs`
  directory does not exist. If a file disappears between inspection and deletion,
  skip `Errno::ENOENT` without counting it. Log other `SystemCallError` failures
  with `Rails.logger.warn`, do not count those files, and continue with the rest.
- Leave published blobs without an extension, files under `uploads/`, files not
  ending in `.tmp`, and `.tmp` files at other depths untouched.
- Do not add locking or synchronization, a dedicated temporary directory, a new
  constant, or a setting. Finalization copies a local file and links it promptly;
  a stall lasting over 24 hours is considered rare but has no guaranteed time
  limit. Cleanup can delete the stalled file: the resumed request can return
  500 or 404 `BLOB_UPLOAD_UNKNOWN` and must re-upload the layer. It cannot
  publish an incorrect blob or change an already published blob. A dedicated
  directory would expand the change and require revisiting the same-filesystem
  requirement of `File.link`.
- This is a compatible PATCH fix; no architecture decision record is required.

## Steps

1. Write the tests below first. Run both test files before changing production
   code and confirm the specified failures.
2. Implement `BlobStore#cleanup_stale_temp_files` with the scope, boundary,
   return value and per-file error handling in Decisions.
3. In `CleanupOrphanedBlobsJob#perform`, call
   `blob_store.cleanup_stale_temp_files` after the existing three cleanup calls;
   preserve their order and behavior.
4. Add one operator-facing English entry under `## Unreleased` → `### Fixes` in
   `CHANGELOG.md`: temporary files left by forced termination during
   finalization are removed by the cleanup job after 24 hours; no upgrade action
   is required.
5. Run the verification checks. Keep structural and behavioral changes in
   separate commits if commits are made; do not commit or push as part of this
   task.

## Tests to write first

In `test/services/blob_store_test.rb`, freeze time with `travel_to` and set file
modification times with `File.utime`:

- A 25-hour-old `blobs/sha256/ab/<hash>.<random>.tmp` is deleted and counted in
  the return value.
- A newly created `.tmp` remains.
- A blob published with `put` remains with its contents intact even when its
  modification time is 25 hours old.
- A `.tmp` exactly 24 hours old remains, while one 24 hours and one second old
  is deleted.
- When the `blobs` directory is absent, the return value is 0.

In `test/jobs/cleanup_orphaned_blobs_job_test.rb`, verify that
`CleanupOrphanedBlobsJob.perform_now` deletes a 25-hour-old `.tmp` and keeps a
new `.tmp`.

Before implementation, the service tests must error with `NoMethodError`, and
the job test must fail because the old file remains.

## Verification

| Check or command | When | Expected result |
|---|---|---|
| `bin/rails test test/services/blob_store_test.rb test/jobs/cleanup_orphaned_blobs_job_test.rb` | before implementation | Nonzero; service tests error with `NoMethodError` and the job test fails because the old file remains. |
| `bin/rails test test/services/blob_store_test.rb test/jobs/cleanup_orphaned_blobs_job_test.rb` | after implementation | Exit code 0. |
| `bin/ci` | at the end | Exit code 0. |
| `git diff --stat 5b0da77` | at the end | Changes are limited to the service, job, two test files, `CHANGELOG.md`, and this instruction document. |
| Existing tests | at the end | No existing tests are modified or deleted. |

Report each command with its exit code.

## Out of scope

- Changes to `script/ops/backup.sh` or upload session cleanup logic.
- Locking or synchronization.
- RT-04, RT-06, and RT-07.
- A new architecture decision record; this is a compatible PATCH fix.
- Bumping the version.
