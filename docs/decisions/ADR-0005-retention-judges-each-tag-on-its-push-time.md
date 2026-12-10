# ADR-0005: Retention deletes a tag only when the tag's own last push is older than the window

- **Status:** Accepted
- **Date:** 2026-12-10
- **Supersedes:** (none)
- **Superseded by:** (none)

## Context

With `RETENTION_ENABLED=true`, `EnforceRetentionPolicyJob` deleted every
unprotected tag of a manifest whose `last_pulled_at` was older than
`RETENTION_DAYS_WITHOUT_PULL` (or NULL) and whose `pull_count` was below
`RETENTION_MIN_PULL_COUNT`. It never looked at when the tag was pushed, so the
next run deleted (review item INT-01,
`docs/research/2026-12-07-feature-review-improvements.md`):

1. a tag pushed just now on a manifest that was never pulled;
2. a new tag pushed onto an old, rarely pulled manifest (the push reuses the
   manifest row and its pull history);
3. an old tag re-pushed with the same digest (the push did not touch the tag).

The deleted tag's manifest and blobs then went to GC. This was the documented
criterion (README, design spec, `TEST_PLAN.md` UC-JOB-002 e4), so changing it
changes documented behavior and ADR-0003 requires an ADR, a release note and a
migration path.

Options considered:

1. Keep the criterion and document that a never-pulled new tag is deleted.
2. Also require the tag's own last push to be older than the window.
3. Exclude never-pulled manifests entirely (keeps case 2 and 3 broken).

## Decision

Option 2 (owner decision, 2026-12-10). A tag is deleted by retention only when
the manifest meets the existing pull criteria **and** the tag's own last push
time is older than `RETENTION_DAYS_WITHOUT_PULL`. The push time is a new column,
`tags.pushed_at` (not null), set when a tag is created, when a push moves it to
another manifest, and when the same digest is pushed to it again (no `TagEvent`
and no `updated_at` change for that). `updated_at` keeps its meaning, so the
repository page's tag order is unchanged. The job re-checks the push time under
the repository lock, so a push that lands after selection keeps the tag.

The real last push of an existing tag is unknown (earlier releases did not
record a same-digest re-push), so the migration (`AddPushedAtToTags`) sets
`pushed_at` to the upgrade time for every existing tag and leaves `created_at`
and `updated_at` untouched.

## Consequences

- Positive: a tag pushed inside the window is never deleted by retention,
  whatever its manifest's pull history.
- Negative: a tag that is re-pushed regularly (for example by CI) is never
  expired even if nobody pulls it. Retention deletes no existing tag until one
  full `RETENTION_DAYS_WITHOUT_PULL` window after the upgrade.
- Neutral: no operator action; the migration runs on boot with `db:prepare`.
  The column is `NOT NULL` with the database default `CURRENT_TIMESTAMP`, so
  code from an earlier release (after a rollback, or an old process still
  running during a deploy) that inserts tags without it keeps working and its
  tags get the insert time; rolling back therefore needs no schema step. Such a
  release does not refresh `pushed_at` on a move or a same-digest re-push, so
  tags pushed again while it runs keep their earlier push time. Installs with
  retention off (the default) see no difference.
