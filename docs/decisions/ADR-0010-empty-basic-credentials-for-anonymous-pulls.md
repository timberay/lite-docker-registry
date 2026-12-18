# ADR-0010: Treat empty Basic credentials as absent for anonymous pulls

- **Status:** Accepted
- **Date:** 2026-12-18
- **Supersedes:** ADR-0004
- **Superseded by:** (none)

## Context

ADR-0004 excluded the registry ping from anonymous access and required
verification of supplied credentials even on anonymous endpoints.

On 2026-12-18, RT-05 measured Podman 6.2.1 running with `--privileged` and
Skopeo 1.25.1 against Docker Compose with Caddy and anonymous pull enabled.
Both continued after the initial `401` challenge, sent `Basic Og==` on the
manifest request, and stopped at its `401` response. Neither requested a blob.

Podman had not been measured when ADR-0004 was accepted.

## Decision

`V2::BaseController` continues to exclude `base#index` from anonymous endpoints.
Requests supplying an `Authorization` header are verified even on anonymous
endpoints, and invalid credentials receive `401`, with one exception.

When anonymous pull is enabled, an otherwise eligible anonymous read treats
Basic credentials as absent only when strict Base64 decoding yields exactly
`:`. The scheme comparison is case-insensitive and the separator is one ASCII
space.

The registry ping and all write requests retain their existing authentication
requirements.

On 2026-12-18, Podman 6.2.1 with `--privileged` and Skopeo 1.25.1 both completed
the pull with exit code 0, received a `401` Basic challenge on the registry
ping and `200` responses to their `Basic Og==` manifest, config and layer
requests, and matched all three published digests.

## Consequences

- Positive: the measured empty-credential manifest requests become eligible
  for anonymous access. Nonempty stale credentials still fail verification.
- Negative: an explicitly configured empty username and password are
  indistinguishable from the measured anonymous credentials.
- Neutral: headerless anonymous reads retain their existing behavior.
  Unauthenticated registry pings continue to return `401` with a Basic challenge.
