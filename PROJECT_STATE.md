# PROJECT_STATE

> Lifecycle Stage: Launch (since 2026-12-07)
> Last Updated: 2026-12-18T15:20:00+09:00 by Tonny Kim (session: runtime-issues-rt)

## Current Phase
Phase 6 — `lite-registry-v4.0.0` released 2026-12-17 (SemVer MAJOR: the project is
renamed to `lite-registry`, repository `timberay/lite-registry`, with every runtime
identifier; global admin follows `REGISTRY_ADMIN_EMAIL`; see `CHANGELOG.md` and
`docs/INSTALL.md` → Upgrading → From 3.x to 4.0.0).
Previous release: `lite-docker-registry-v3.1.0` (2026-12-12, SemVer MINOR).
Runtime issues RT-01–RT-08 are done and unreleased (2026-12-18; `CHANGELOG.md` → Unreleased;
design `docs/designs/2026-12-17-runtime-issues-design.md`, tasks
`docs/tasks/2026-12-17-runtime-issues-task.md`). No open task; next feature cycle not started.

## Locked Decisions
See `docs/decisions/README.md` for the index. Locked entries appear here as one-line pointers.

- ADR-0000 — Adopt PROJECT_STATE + ADR + Hooks orchestrator (Accepted)
- ADR-0001 — Quality gates owned by pre-commit + local `bin/ci`; no GitHub CI (Accepted)
- ADR-0002 — Pre-commit excludes encrypted credentials, gates rubocop on the bundle (Accepted)
- ADR-0003 — Transition lifecycle stage from Setup to Launch (Accepted, 2026-12-07)
- ADR-0004 — Challenge the registry ping so `docker login` and `docker push` work with anonymous pull on (Superseded by ADR-0010, 2026-12-08)
- ADR-0005 — Retention deletes a tag only when the tag's own last push is older than the window (Accepted, 2026-12-10)
- ADR-0006 — GC keeps a tagless manifest for 24 hours after it lost its last tag (Accepted, 2026-12-10)
- ADR-0007 — A tag-reference manifest DELETE removes only that tag (Accepted, 2026-12-10)
- ADR-0008 — Web read pages require sign-in when anonymous pull is off (Accepted, 2026-12-10)
- ADR-0009 — Global admin follows `REGISTRY_ADMIN_EMAIL` on every check (Accepted, 2026-12-13)
- ADR-0010 — Treat empty Basic credentials as absent for anonymous pulls (Accepted, 2026-12-18)

## Active Work
- Deployed 3.x installs: apply the 4.0.0 upgrade (docs/INSTALL.md → Upgrading →
  From 3.x to 4.0.0: data volume copy, systemd units, re-sign-in)
- Deployed 2.x installs: apply the 3.0.0 upgrade checklist (docs/INSTALL.md → Upgrading → From 2.x to 3.0.0)
- Verify real Google sign-in after deploy (omniauth 2.2.0 / oauth2 2.1.0 bump)
- Existing 1.x Compose installs: migrate data volume (docs/INSTALL.md → Upgrading → From 1.x)
- Remaining review items (docs/research/2026-12-07-feature-review-improvements.md 7.4–7.6):
  AUTH-02 minimal fix, OPS-05 (local L1–L7 done in `script/ops`; production
  steps S1–S6 on hold until the production server is ready), SEC-03, OPS-02/OPS-03 measurement,
  production data checks (SEC-01 steps 4–5, INT-09 step 3)
- Pre-existing risk recorded, not fixed: Compose path cuts downloads slower than
  ~270 KiB/s via Puma's fixed 10-second write timeout
- Recorded by the RT work, not fixed: the largest production repository size is unconfirmed
  (RT-04 was measured at assumed sizes); web repository deletion can still fail on
  `pull_events` rows that point at another repository's manifest (unchanged behavior), and
  it may leave `untagged_at` unset when it removes a tag that points at another repository's manifest;
  RT-02's two error paths have no test

## Open Questions
(none)

## Out of Scope
(none)

## Last Updated
(see header)
