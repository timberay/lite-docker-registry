# ADR-0003: Transition lifecycle stage from Setup to Launch

- **Status:** Accepted
- **Date:** 2026-12-07
- **Supersedes:** (none)
- **Superseded by:** (none)

## Context

`PROJECT_STATE.md` still says Lifecycle Stage `Setup` (since 2026-06-08), but
the project has shipped two releases: `v1.0.0` (2026-06-08, "first production
release") and `lite-docker-registry-v2.0.0` (2026-12-07, repository rename plus
Rails 8.1.4.1 security patches). The core use cases (Docker Registry V2 push/pull,
web UI, Google OAuth + PAT auth) run end-to-end, and the Docker Compose and Kamal
install paths are documented for external operators. The owner declares that the
project now serves external users. `docs/standards/LIFECYCLE.md` requires an ADR for
any transition into Launch.

## Decision

Move the Lifecycle Stage from `Setup` straight to `Launch`, skipping `Pilot`
(a forward skip, which LIFECYCLE.md allows). From now on, changes follow the
Launch posture: put stability and backwards compatibility first, and give every
breaking change a migration path, release notes, and an ADR.
`docs/PRE_SERVER_REGISTRATION_TODO.md` remains the gate for each real-mode server
deployment. 83 of its items are still open, including decisions D1–D8 and D10.

## Consequences

- Positive: The recorded stage now matches reality (two releases with breaking-change
  migration guidance), so AI sessions default to the stability-first posture.
- Negative: Changes get slower, because every breaking change now needs a migration
  plan and an ADR, and the 83 open pre-server checklist items must be resolved per
  deployment rather than deferred as "setup" work.
- Neutral: Pilot never applied as a recorded stage; v1.0.0 → v2.0.0 already followed
  Launch-style practice (SemVer major bump, migration notes).
