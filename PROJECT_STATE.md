# PROJECT_STATE

> Lifecycle Stage: Launch (since 2026-12-07)
> Last Updated: 2026-12-07T16:07:43+09:00 by Tonny Kim (session: stage-launch-transition)

## Current Phase
Phase 6 complete — `lite-docker-registry-v2.0.0` released 2026-12-07
(repo renamed `timberay/open-repo` → `timberay/lite-docker-registry`; Rails 8.1.4.1).
No active spec/plan; next feature cycle not started.

## Locked Decisions
See `docs/decisions/README.md` for the index. Locked entries appear here as one-line pointers.

- ADR-0000 — Adopt PROJECT_STATE + ADR + Hooks orchestrator (Accepted)
- ADR-0001 — Quality gates owned by pre-commit + local `bin/ci`; no GitHub CI (Accepted)
- ADR-0002 — Pre-commit excludes encrypted credentials, gates rubocop on the bundle (Accepted)
- ADR-0003 — Transition lifecycle stage from Setup to Launch (Accepted, 2026-12-07)

## Active Work
- Verify real Google sign-in after deploy (omniauth 2.2.0 / oauth2 2.1.0 bump)
- Existing Compose installs: migrate data volume (docs/INSTALL.md → Upgrading)

## Open Questions
(none)

## Out of Scope
(none)

## Last Updated
(see header)
