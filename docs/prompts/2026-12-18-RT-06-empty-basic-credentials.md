# RT-06: Treat empty Basic credentials as absent for anonymous pulls

Source: `docs/tasks/2026-12-17-runtime-issues-task.md` row RT-06 and common
completion criteria; design: `docs/designs/2026-12-17-runtime-issues-design.md`
sections 5.6, 6 (RT-05 anonymous pulls), and 7; design judgment:
`tmp/rt06/design-notes.md` sections 1–6.

## Task

Treat Basic credentials with both username and password empty as absent on
otherwise eligible anonymous reads. Preserve the registry ping challenge and
write authentication. Replace ADR-0004 after real-client verification.

The owner approved superseding ADR-0004 on 2026-12-18. The prerequisite of at
least one RT-05 client classified as (다) is met: Podman 6.2.1 with
`--privileged` and Skopeo 1.25.1 both reached the manifest request and stopped
on its 401 (`docs/designs/2026-12-17-runtime-issues-design.md` section 6).

## Context

`V2::BaseController` allows anonymous GET and HEAD only for its listed read
actions, excludes `base#index`, and currently rejects any present authorization
header before calling `Auth::V2Credentials.verify`
(`app/controllers/v2/base_controller.rb:35-65`). The shared verifier decodes
Basic credentials and delegates to the personal access token authenticator
(`app/services/auth/v2_credentials.rb:1-29`). Existing anonymous and
credentialed regression coverage is in
`test/integration/anonymous_pull_regression_test.rb`.

ADR-0004 keeps the ping challenged and requires supplied credentials to be
verified (`docs/decisions/ADR-0004-challenge-registry-ping-for-docker-login.md`
Decision). RT-05 observed `Basic Og==` on the failing manifest requests, not
blob requests, in the recorded environment (design section 6). A client that
stops at the `GET /v2/` 401 is not fixed by this change (design section 5.6).

## Decisions

- Add only one private method, `empty_basic_credentials?`, immediately below
  `anonymous_pull_allowed?` in `V2::BaseController`. Split with
  `String#partition(" ")` at the first ASCII space, compare the scheme using
  case-insensitive `String#casecmp`, and decode the entire remainder with
  `Base64.strict_decode64`; return true only for exactly `":"`. Rescue only
  `ArgumentError` and return false. Do not strip extra whitespace. In
  `anonymous_pull_allowed?`, return false for a present `Authorization` header
  only when it is not empty Basic credentials; retain all existing flag,
  method, and endpoint restrictions (`tmp/rt06/design-notes.md` sections 1, 3).
- Scheme case and the single-space boundary are conclusions of the design
  judgment, not boundaries specified in design section 5.6
  (`tmp/rt06/design-notes.md` section 1).
- Allowed requests retain their original header but are handled like headerless
  anonymous requests: no current user or personal access token, no token usage
  update, and the same manifest aggregation and repository permissions. A
  manifest GET increments `pull_count` and updates `last_pulled_at` without a
  `PullEvent`; HEAD does not record either. Blob access retains its existing
  `touch_access!`; read requests retain their existing rate-limit treatment
  (`tmp/rt06/design-notes.md` section 2). Existing headerless and authenticated
  tests cover their unchanged paths; add the comparisons below for the new path.
- Do not change code in `Auth::V2Credentials`, `Auth::PatAuthenticator`, or
  any file other than the controller. Keep structural and behavioral changes
  in separate commits if commits are later made.

## Steps

1. Add the tests below without modifying or deleting existing tests. Run the
   regression file before implementation and confirm that only the specified
   new 200 expectations fail; the 401 regression cases already pass.
2. Implement the controller change and update its authorization comment to
   state only the empty-user, empty-password Basic exception and continued
   verification of other headers.
3. Update the Docker CLI paragraph in `README.md:195`, including its ADR-0004
   link, and the credentials paragraph in `docs/INSTALL.md:343-346` to describe
   only that exception and continued verification of other headers. Add an
   operator-facing English entry under `CHANGELOG.md` `## Unreleased` with the
   same facts. Do not broaden the claims.
4. Perform Real-client verification below. If it fails, run cleanup, stop and
   report the observed result; do not fix the failure as part of verification.
   A failure at the ping 401 may be outside this fix.
5. After successful real-client verification, draft and apply the ADR changes
   below. Show the owner the complete new ADR and the single-line ADR-0004 diff
   for approval before writing them, following `.claude/commands/supersede.md`
   steps 5–8. Do not stage or commit; the script must not run `git add` or
   commit. Run the remaining verification checks and report their exit codes.

## Tests to write first

Add tests to `test/integration/anonymous_pull_regression_test.rb`. Unless
specified otherwise, use an existing manifest, anonymous pull enabled, a GET
of its manifest, and no rate limiting. Header values below are literal;
`\t` means one tab and `[space]` means one trailing ASCII space. Check the
actual header that reaches the controller for the trailing-space case: HTTP
intermediaries can remove it. If the integration test cannot deliver that space
to the controller, state why it cannot be tested.

These new 200 expectations must fail before implementation, currently with 401:

| Request and `Authorization` input | Expected status | Additional assertion |
|---|---|---|
| Manifest GET, `Basic Og==` | 200 | Compare with a headerless GET of the same manifest: each increments `pull_count` by 1, updates `last_pulled_at`, and creates no `PullEvent`. |
| Manifest GET, `basic Og==` | 200 | Same empty credentials with lowercase scheme. |
| Manifest GET, `BASIC Og==` | 200 | Same empty credentials with uppercase scheme. |
| Manifest HEAD, `Basic Og==` | 200 | No manifest aggregation or `PullEvent`, matching headerless HEAD. |
| Tag-list GET, `Basic Og==` | 200 | Representative additional anonymous read endpoint. |

These regression cases pass before implementation and must continue to pass:

| Request and `Authorization` input | Expected status | Additional assertion |
|---|---|---|
| Manifest GET, `Basic  Og==` | 401 | Two separator spaces. |
| Manifest GET, `Basic\tOg==` | 401 | Tab separator. |
| Manifest GET, `Basic Og==[space]` | 401 | Only if the trailing space actually reaches the controller. |
| Manifest GET, `Basic Og` | 401 | Missing padding. |
| Manifest GET, `Basic Og==!` | 401 | No `ArgumentError` escapes. |
| Manifest GET, `Basic dTo=` | 401 | `u:`: only password empty. |
| Manifest GET, `Basic OnA=` | 401 | `:p`: only username empty. |
| Manifest GET, `Basic Ojo=` | 401 | Decodes to `::`, not `:`. |
| `GET /v2/`, `Basic Og==` | 401 | Basic challenge present. |
| Manifest PUT, `Basic Og==` | 401 | Basic challenge present. |
| Manifest GET, `Basic Og==`, anonymous pull disabled | 401 | Set `REGISTRY_ANONYMOUS_PULL=false` through the test configuration. |
| Manifest GET, Basic header containing a revoked token | 401 | Use the revoked token and its email. |
| Manifest GET, Basic header containing an expired token | 401 | Use the expired token and its email. |
| Manifest GET, Basic header containing a valid token with wrong email | 401 | Use a mismatched email. |
| Manifest GET, Basic header containing an invalid token, immediately after `Basic Og==` succeeds on the same path | 401 | The preceding empty-credential request is 200 after implementation. |
| Manifest GET, Basic header containing a valid token and email | 200 | Existing test verifies `last_used_at` is updated; preserve it. |
| Manifest GET and HEAD, no `Authorization` header | 200 | Existing tests cover unchanged headerless reads. |

The sequential invalid-token assertion remains a 401 regression before
implementation; its preceding 200 assertion fails before implementation.
Use explicit header values generated from the test credentials for token cases
and record those inputs in the tests without exposing real tokens. The blob
side effect and rate-limit behavior are unchanged existing paths; real-client
verification below exercises blob reads. No new blob-specific integration test
is required because the existing test documents its on-disk fixture constraint
(`test/integration/anonymous_pull_regression_test.rb:20-24`); no rate-limit
configuration changes are in scope (`tmp/rt06/design-notes.md` section 2).

## Real-client verification

Follow `tmp/rt06/design-notes.md` section 4 and use the scripts in `tmp/rt05/`
as the starting point. Put scripts and evidence only under `tmp/rt06/`.
The exact commands to run outside the sandbox, in order, are:

```sh
bash tmp/rt06/01-up.sh
bash tmp/rt06/02-pull.sh
bash tmp/rt06/04-clean.sh
```

Run `04-clean.sh` even if an earlier command fails. Do not repair a failed
verification: clean up, stop, and report. An integration-test 200 alone does
not complete RT-06 (task row RT-06; design section 7).

1. Use a new random project name and dedicated volume, record ownership and
   initial container, volume, image, network and project inventories, and check
   port availability. Use Docker Compose 5.0.0, Caddy 2.11.9,
   `http://caddy:18085`, anonymous pull enabled, and the RT-05 test environment.
   Pin Caddy to the digest in `tmp/rt05/evidence/initial/image-keys.txt:14`.
   After extracting the server copy, overlay the working-tree
   `app/controllers/v2/base_controller.rb` and compare hashes of the original,
   copy, and running container file. Repeat the overlay on every rerun.
   Publish the test image with test credentials, then confirm anonymous
   manifest GET 200 and ping 401. Do not use the real `.env` or
   `RAILS_MASTER_KEY`. Keep raw tokens only in a mode `0600` file; never print
   them or retain them in output, evidence or documents; delete it in cleanup.
2. Use fresh containers and an empty `/empty.json` for each client. Pin images:
   `quay.io/podman/stable@sha256:101e9b51a315c945d47329cce6adf233eef0fcc0837b88c4bfd499ad487f33d0`
   for Podman 6.2.1 and
   `quay.io/skopeo/stable@sha256:63a9cf9cc299bcf108647972be36e78afb5db09318382e6c9117966a5a315391`
   for Skopeo 1.25.1. Apply `--privileged` only to the Podman container; do
   not mount host storage or the Docker socket. Retain Podman's
   `--storage-driver=vfs` and other RT-05 arguments. Retain the Skopeo copy
   command without `--src-no-creds`. Capture each client's request order,
   authorization form, response and packet loss after authenticated publication.
3. Both clients must satisfy all four conditions: exit code 0; `/v2/` returns
   401 with a challenge; the `Basic Og==` manifest request and both config and
   layer blob requests return 200; downloaded manifest, config and layer
   digests match the values published in this run. Before removing the Podman
   container, compare `image inspect` image digest, config ID and layer values;
   compare Skopeo's `/tmp/result` file hashes before removing its container.
   The test layer is uncompressed (`tmp/rt05/image-metadata.py:15-29`).
   Save results and capture evidence under `tmp/rt06/evidence/` without tokens.
4. Clean only resources created by this run, comparing ownership records and
   identifiers. For pinned images compare initial image IDs and repository
   digests, not tags alone. Do not overwrite existing image tags or use global
   cleanup. Remove the test secrets and server copy; compare final container,
   volume, image, network and project inventories to the initial inventories
   and retain evidence of no remaining run resources.

## ADR

After the client verification succeeds, follow
`.claude/commands/supersede.md`: confirm ADR-0004 is Accepted and the next
number is 0010, then draft `docs/decisions/ADR-0010-<kebab-slug>.md` in the
existing ADR format (for example ADR-0009), with Status Accepted, Date
2026-12-18 and `Supersedes: ADR-0004`. Start from the English draft in
`tmp/rt06/design-notes.md` section 5. Preserve ADR-0004's decision and add only
the empty-credentials exception. Reference ADR-0004 in Context and use only
RT-05's measured client facts; make no claims about unmeasured clients. Add one
truthful sentence with the verification date, client versions and success
results after testing.

Show the complete new ADR and the ADR-0004 status diff to the owner and obtain
approval before writing. Change only ADR-0004's `Status:` line to
`Superseded by ADR-0010`; leave its `Superseded by:` header as `(none)` and its
body unchanged. Although existing ADR templates include that separate header,
`.claude/commands/supersede.md` step 6 and `docs/decisions/README.md` Rules
allow only the Status line to change. Update the ADR index to mark ADR-0004
Superseded and ADR-0010 Accepted, and append ADR-0010 to the Locked Decisions
in `PROJECT_STATE.md`.

## Verification

| Check or command | When | Expected result |
|---|---|---|
| `bin/rails test test/integration/anonymous_pull_regression_test.rb` | before implementation | Nonzero: only the specified new 200 expectations fail; 401 regressions already pass. |
| `bin/rails test test/integration/anonymous_pull_regression_test.rb` | after implementation | Exit code 0. |
| `bin/ci` | at the end | Exit code 0. |
| Client status, request captures and digest evidence under `tmp/rt06/evidence/` | after both pulls | For each client all four success conditions above hold. |
| Final and initial inventories | after cleanup | No resources from this run remain. |
| ADR index | after approval | ADR-0004 is Superseded by ADR-0010; ADR-0010 is Accepted. |
| ADR-0004 diff | after approval | Only its Status header line changed. |
| `git diff --stat 859d664` | at the end | Changes limited to tracked files: `app/controllers/v2/base_controller.rb`, `test/integration/anonymous_pull_regression_test.rb`, `README.md`, `docs/INSTALL.md`, `CHANGELOG.md`, `docs/decisions/ADR-0004-challenge-registry-ping-for-docker-login.md`, `docs/decisions/README.md`, and `PROJECT_STATE.md`. |
| `git status --short --untracked-files=all` | at the end | In addition to the tracked files above, the only untracked files are this instruction document and `docs/decisions/ADR-0010-<kebab-slug>.md`; ignored files under `tmp/` do not appear, and no other paths appear. |
| Existing tests | at the end | No existing tests modified or deleted. |

Report each command and its exit code, evidence paths, cleanup results, and any
behavior that could not be tested with its reason.

## Out of scope

- Bearer token authentication or anonymous `GET /v2/`.
- Changes to `Auth::V2Credentials`, `Auth::PatAuthenticator`, or Rack::Attack
  configuration.
- Changes to the design document or task table; the parent marks the task done.
- RT-04, version bumps, or documentation claims about unmeasured clients.
- Committing or pushing.
