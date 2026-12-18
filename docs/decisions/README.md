# Architecture Decision Records

Append-only log. Each ADR captures one decision: what was decided, why, and the consequences.

## Authoring

- `/decide` — draft a new ADR from conversation context
- `/supersede ADR-NNNN` — reverse a previously accepted ADR

## Rules

- Numbering is monotonic from `0000`. Never reused, never renumbered.
- `Accepted` ADRs are immutable. To reverse one, run `/supersede`.
- The only post-acceptance edit allowed is updating the `Status:` header to `Superseded by ADR-XXXX`.

## Index

| # | Title | Status | Date |
|---|-------|--------|------|
| 0000 | Adopt PROJECT_STATE + ADR + Hooks orchestrator | Accepted | 2026-05-23 |
| 0001 | Quality gates owned by pre-commit + local `bin/ci`; no GitHub CI | Accepted | 2026-06-08 |
| 0002 | Pre-commit excludes encrypted credentials and gates rubocop on the bundle | Accepted | 2026-06-08 |
| 0003 | Transition lifecycle stage from Setup to Launch | Accepted | 2026-12-07 |
| 0004 | Challenge the registry ping so `docker login` and `docker push` work with anonymous pull on | Superseded by ADR-0010 | 2026-12-08 |
| 0005 | Retention deletes a tag only when the tag's own last push is older than the window | Accepted | 2026-12-10 |
| 0006 | GC keeps a tagless manifest for 24 hours after it lost its last tag | Accepted | 2026-12-10 |
| 0007 | A tag-reference manifest DELETE removes only that tag | Accepted | 2026-12-10 |
| 0008 | Web read pages require sign-in when anonymous pull is off | Accepted | 2026-12-10 |
| 0009 | Global admin follows `REGISTRY_ADMIN_EMAIL` on every check | Accepted | 2026-12-13 |
| 0010 | Treat empty Basic credentials as absent for anonymous pulls | Accepted | 2026-12-18 |
