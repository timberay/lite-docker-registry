# RT-04: Batch repository deletion

Source: `docs/tasks/2026-12-17-runtime-issues-task.md:6,20`; design:
`docs/designs/2026-12-17-runtime-issues-design.md` sections 5.4 and 6
(RT-04); implementation judgment: `tmp/rt04/impl-notes.md` sections ①–④.

## Task

Implement batch deletion for the web repository delete. On 2026-12-18 the owner
reviewed the measurements and decided to implement the plan in design section
5.4: keep one transaction, decrement blob reference counts in bulk, and delete
child rows with `delete_all` (design sections 5.4 and 6).

## Context

The deletion took 4.569, 25.013 and 92.696 seconds for 1,000, 5,000 and
20,000 manifests respectively. During deletion, concurrent requests failed
because of database locks: 0, 60 and 262 failures respectively (design section
6, RT-04 tables). Production scale and hardware were not confirmed; the sizes
are assumed. SQL statement counts alone do not prove improvement (design
sections 5.4 and 6; `tmp/rt04/impl-notes.md` question 6).

The existing controller checks authorization before deletion, performs the
reference decrements and parent deletion in a transaction, and redirects to the
home page with a notice on success (`app/controllers/repositories_controller.rb:40-64`;
`tmp/rt04/impl-notes.md` question 1).

## Decisions

- In the same transaction, aggregate `COUNT(*)` by `blob_id` from `layers`
  joined on `layers.manifest_id = manifests.id`, with the target repository key
  bound to `manifests.repository_id`. Use an `UPDATE blobs ... FROM` whose
  aggregate subquery matches `blob_id` to `blobs.id`, setting
  `references_count` to `COALESCE(references_count, 0) - count`. Count repeated
  layers within and across manifests. Exclude `config_digest`; do not clamp
  negative counts or change `updated_at` (`tmp/rt04/impl-notes.md` question 2).
- Verify that the deployment's SQLite supports `UPDATE ... FROM` (SQLite
  3.33 or later); its version is unconfirmed. Record the SQLite version inside
  the remeasurement container as evidence. Do not assume the locally observed
  3.54.1 is the deployed version (`tmp/rt04/impl-notes.md` question 2).
- Delete in this order: `tags` → `pull_events` → `layers` → `manifests` →
  `tag_events` → `blob_uploads` → `repository_members` → parent. Scope
  `pull_events` and `layers` by a subquery of target manifest keys; scope the
  other children by repository key. Use model-level `where` and `delete_all`,
  then retain parent `destroy!`. Do not use large `IN` bindings
  (`tmp/rt04/impl-notes.md` questions 3 and 6).
- The last-tag `untagged_at` update and tag counter changes can be omitted for
  manifests also being deleted. Preserve identities, blob rows and files, and
  unfinished upload directories; do not immediately delete files. Existing
  cleanup jobs handle uncompleted upload directories and temporary files after
  24 hours, and unreferenced blobs after a one-hour grace and a real-reference
  recheck (`tmp/rt04/impl-notes.md` question 1). An incorrect count can make a
  shared blob eligible too early; the cleanup job rechecks actual references
  (design section 5.4, caution).
- Put the new private methods in the controller. The estimate of five extra
  empty-association queries is unconfirmed; the implementation owner must
  verify it rather than treat it as a measured result
  (`tmp/rt04/impl-notes.md` questions 3 and 4). If commits are later made,
  keep structural and behavioral changes in separate commits. Compatibility is
  PATCH; no ADR is needed; rollback is a commit revert (task common conditions;
  design section 5.4).

## Steps

1. Add the tests below first, without changing existing tests. Run the controller
   test file and establish that only the new SQL statement-count test fails
   before implementation (`tmp/rt04/impl-notes.md` question 5).
2. Change `app/controllers/repositories_controller.rb`: `destroy`, new private
   methods, and the comment currently at lines 41–43 so it describes the new
   behavior. Add tests only to `test/controllers/repositories_controller_test.rb`.
   Add an entry under `CHANGELOG.md` `## Unreleased` → `### Fixes`
   (task row RT-04; design section 5.4).
3. The search for old per-layer deletion descriptions used
   `references_count`, `decrement`, `each.*layer`, `layer.*each`, `callback`,
   `묶음 삭제`, `참조 수`, `레이어마다`, repository deletion terms, and
   `repository.manifests.includes`. It found historical code examples in
   `docs/superpowers/plans/2026-04-13-self-hosted-registry-plan.md:2628` and
   `docs/superpowers/plans/2026-04-24-registry-auth-stage2-plan.md:1365`;
   leave these code examples in historical plan documents unchanged. The only
   outdated comment describing current behavior to update is the controller
   comment at lines 41–43. Do not change the existing comment near
   `test/controllers/repositories_controller_test.rb:384` ("Repository#destroy
   decrements blob refs via dependent associations"); report it if it becomes
   false under the new behavior. The design section 5.4
   `원인(확인)` line is a premeasurement record: leave it unchanged.
4. Remeasure as described below. Record results in design section 6, RT-04.
   Run the remaining checks and report commands, exit codes, evidence and
   cleanup results. Do not commit or push.

## Tests to write first

Add tests to `test/controllers/repositories_controller_test.rb`
(`tmp/rt04/impl-notes.md` question 5). Existing tests, including the injected
failure at `test/controllers/repositories_controller_test.rb:36-70`, must not
be changed and must continue to pass.

This test must fail before implementation:

| Input and measurement | Expected result |
|---|---|
| Same owner and configuration; compare repositories with 1 and 50 manifests, each with 10 layers. After login, count `sql.active_record` for each delete request using `ActiveSupport::Notifications.subscribed`; exclude `SCHEMA`, `TRANSACTION` and cache hits. | Both deletions succeed; their positive SQL statement counts are equal. Do not assert a fixed total. |

These regression tests are expected to pass before implementation and must
continue to pass:

| Input | Expected result |
|---|---|
| A shared blob has two references in one target manifest, one in another target manifest and one in another repository; add a target-only blob with one reference and a config-only blob with zero. | Shared count 4 → 1, equal to remaining `Layer` rows; target-only 1 → 0; config-only stays 0; `updated_at` stays unchanged. |
| A blob with `NULL` count has one target layer. | Its count becomes −1. |
| Populate all seven target child kinds, another repository and its history, identities, blob rows and files, and an unfinished upload directory; delete the target. | No target `tags`, `pull_events`, `layers`, `manifests`, `tag_events`, `blob_uploads` or `repository_members` remain when queried by their pre-delete keys. The other repository and history, identities, blob rows and files, and unfinished directory remain. |
| Inject an exception at parent `destroy!` after child deletion and count decrement. | Parent, children and reference counts are restored. |

## Remeasurement

Use the same environment and load at 1,000, 5,000 and 20,000 manifests
(design section 6, RT-04; task row RT-04). Modify scripts only under the
Git-ignored `tmp/rt04/` to write after-implementation evidence to
`tmp/rt04/evidence-after/`; read `tmp/rt04/evidence/` only and do not change
it. Start the server from a commit copy overlaid with the working-tree
`app/controllers/repositories_controller.rb`. Record evidence that the running
container file's SHA-256 matches the working tree, following the
`controller-hashes.txt` method in `tmp/rt06/01-up.sh`. Record the SQLite
version in that container too.

Execute exactly these three commands, in order, with no arguments or environment
variables. Run cleanup even if an earlier command fails:

```sh
bash tmp/rt04/01-up.sh
bash tmp/rt04/02-measure.sh
bash tmp/rt04/04-clean.sh
```

All other measurement methods, load, failure definitions, stop conditions and
safety rules are the same as
`docs/prompts/2026-12-18-RT-04-repository-delete-measurement.md`.
The problem that motivated implementation, concurrent request failures, must
be reduced compared with before implementation, and failure counts must not
increase at any size; the before counts are 0, 60 and 262 respectively (task
row RT-04; design section 6; `tmp/rt04/impl-notes.md` question 6). If the
condition is not met, clean up, stop and report the numbers; do not try to fix
it during remeasurement.

Add a Korean `구현 후 재실측` table and limitations to the RT-04 subsection
of design section 6. Put before and after values side by side for each size:
deletion duration, and sent, failed, median and maximum for each request type.
Copy the after numbers from the summary files in `tmp/rt04/evidence-after/`.

## Verification

| Check or command | When | Expected result |
|---|---|---|
| `bin/rails test test/controllers/repositories_controller_test.rb` | Before implementation | Nonzero: only the SQL statement-count test fails. |
| `bin/rails test test/controllers/repositories_controller_test.rb` | After implementation | Exit code 0; existing tests unchanged. |
| `bin/rubocop app/controllers/repositories_controller.rb test/controllers/repositories_controller_test.rb` | After implementation | Exit code 0. |
| `bin/ci` | At the end | Exit code 0. |
| Before and after summaries | After remeasurement | Concurrent failures decrease and counts do not increase at any size, against 0, 60 and 262. |
| Working-tree and container controller SHA-256 evidence | After startup | Hashes match. |
| Initial and final inventories | After cleanup | Lists match; no resources from this run remain. |
| `git diff --stat 445aeae` | At the end | Only the controller, controller test, `CHANGELOG.md` and the design document are changed among tracked files. |
| `git status --short --untracked-files=all` | At the end | Report all paths; ignored `tmp/` evidence does not appear. |

Report the unconfirmed deployment SQLite version until checked, the estimated
empty-association queries until checked, and the unconfirmed real-data assumption
below. Report any verification that could not be completed and its reason.

## Out of scope

- Background job deletion (rejected in design section 5.4); moving the logic to
  a model; other deletion paths.
- Negative count clamping.
- Handling tags that point to another repository's manifest. Independent
  foreign keys allow this case; removing its last tag may leave `untagged_at`
  unset. Real data is unconfirmed: record it as an unconfirmed existing
  assumption in the report and do not fix it (`tmp/rt04/impl-notes.md` question 6).
- Handling `pull_events` rows with mismatched repository and manifest references.
  Existing code and the new approach both delete pull history only by target
  manifest keys (`app/models/manifest.rb:12`); the repository has no
  `pull_events` association (`app/models/repository.rb:3-8`), and the foreign
  keys are independent (`db/schema.rb:180-181`). When `repository_id` points to
  the target repository and `manifest_id` points to another repository's
  manifest, the row remains and parent deletion fails on the foreign key
  constraint (`db/schema.rb:181`). When `repository_id` points to another
  repository and `manifest_id` points to a target manifest, the row is deleted
  and parent deletion proceeds. Neither case changes behavior in this work;
  do not fix either case, and record both as unconfirmed in the report.
- Committing or pushing.
