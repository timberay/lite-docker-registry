# ADR-0006: GC keeps a tagless manifest for 24 hours after it lost its last tag

- **Status:** Accepted
- **Date:** 2026-12-10
- **Supersedes:** (none)
- **Superseded by:** (none)

## Context

`CleanupOrphanedBlobsJob` (every 30 minutes) deleted every manifest without a
tag, with no grace (review item INT-05). A manifest pushed by digest only
(`PUT /v2/<repo>/manifests/sha256:…`) or left behind when its tag moved to a
new image was gone at the next run, with its body (`manifests.payload`); pulls
pinned by digest failed, and a pull that fetched the old manifest before the tag
moved could lose layers mid-way. Blobs already had a one-hour grace; manifests
had none. The immediate delete was documented (README, `TEST_PLAN.md`
UC-JOB-001), so ADR-0003 applies.

A grace counted from the manifest's `created_at`/`updated_at` does not work: a
tag move does not touch the old manifest, so an old manifest would still be
deleted right after its tag moved.

## Decision

Owner decision, 2026-12-10:

- Add `manifests.untagged_at`: the time a manifest became tagless. It is set
  when a manifest is stored without a tag (including a digest-only push of an
  already tagless manifest, which restarts it), and when its last tag is deleted
  or moved to another manifest; it is cleared when a tag is attached. `Tag`
  callbacks keep it in step on every path (registry push and delete, Web UI tag
  delete, retention).
- GC deletes a tagless manifest only when `untagged_at` is older than
  `Manifest::UNTAGGED_GRACE_PERIOD` (24 hours), and re-checks tags and the grace
  under the repository lock.
- The migration sets `untagged_at` to the migration time for every manifest
  that is already tagless, so existing untagged manifests get the full grace
  instead of being collected by the first run after the upgrade.
- A tagless manifest with a NULL `untagged_at` has not started its grace. A
  release from before this column (an old process still running during a
  deploy, or a rollback before re-upgrading) leaves it NULL on the tagless
  manifests it creates. Each GC run first sets `untagged_at` to the current time
  on every such manifest, so it is deleted after the normal grace and never in
  that same run.

## Consequences

- Positive: a manifest the server accepted survives at least 24 hours after it
  stops being tagged; digest pins and in-flight pulls of the previous image keep
  working through a tag move.
- Negative: storage for replaced images is reclaimed 24 hours later than before
  (plus the blob grace). To free space at once, delete the manifest by digest.
- Neutral: the migration runs on boot (`db:prepare`). Rolling back to an earlier
  release needs no schema step (the extra column is ignored) and returns to the
  immediate delete.
