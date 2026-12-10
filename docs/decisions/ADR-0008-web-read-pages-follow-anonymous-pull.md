# ADR-0008: Web read pages require sign-in when anonymous pull is off

- **Status:** Accepted
- **Date:** 2026-12-10
- **Supersedes:** (none)
- **Superseded by:** (none)

## Context

`REGISTRY_ANONYMOUS_PULL` gated only the V2 API. The Web UI repository list and
detail, tag detail (which shows the image config, environment variables
included) and tag history (which shows actor emails) were public in every
configuration (review item AUTH-03). The README documented web browsing as
intentionally public, but the setting's description read as if `false` made the
registry private. Changing it changes documented behavior, so ADR-0003 applies.

Options considered:

1. Keep the pages public and say so in the setting's description.
2. Make the pages follow the setting.
3. Add a separate setting for web browsing.

## Decision

Option 2 (owner decision, 2026-12-10). With `REGISTRY_ANONYMOUS_PULL=false`, an
anonymous request to the repository list (`/`, `/repositories`), repository
detail, tag detail or tag history is redirected to `/sign_in`, and the page is
remembered for after sign-in. The check runs before the repository lookup, so an
unknown repository is not revealed by a `404`. With `true` (default) the pages
stay public. Help and sign-in stay public. There is no per-repository read
permission: any signed-in user can read every repository.

## Consequences

- Positive: turning anonymous pull off now keeps image configs and audit
  history from anonymous visitors.
- Negative: installs with `REGISTRY_ANONYMOUS_PULL=false` that relied on public
  browsing (dashboards, links shared outside) now need a Google sign-in.
- Neutral: installs on the default `true` see no change.
