# PROJECT_STATE

> Lifecycle Stage: Setup (since 2026-06-08)
> Last Updated: 2026-12-07T16:02:33+09:00 by Tonny Kim (session: repo-rename-v2-release)

## Current Phase
Phase 6 complete — `lite-docker-registry-v2.0.0` released 2026-12-07
(repo renamed `timberay/open-repo` → `timberay/lite-docker-registry`; Rails 8.1.4.1).
No active spec/plan; next feature cycle not started.

## Locked Decisions
See `docs/decisions/README.md` for the index. Locked entries appear here as one-line pointers.

- ADR-0000 — Adopt PROJECT_STATE + ADR + Hooks orchestrator (Accepted)
- ADR-0001 — Quality gates owned by pre-commit + local `bin/ci`; no GitHub CI (Accepted)
- ADR-0002 — Pre-commit excludes encrypted credentials, gates rubocop on the bundle (Accepted)

## Active Work
- Verify real Google sign-in after deploy (omniauth 2.2.0 / oauth2 2.1.0 bump)
- Existing Compose installs: migrate data volume (docs/INSTALL.md → Upgrading)

## Open Questions
- Lifecycle Stage still `Setup` after v1.0.0 + v2.0.0 releases — transition? (`/state-sync --stage`)

## Out of Scope
(none)

## Last Updated
(see header)
