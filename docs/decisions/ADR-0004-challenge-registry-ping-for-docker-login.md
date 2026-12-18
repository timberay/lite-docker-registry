# ADR-0004: Challenge the registry ping so `docker login` and `docker push` work with anonymous pull on

- **Status:** Superseded by ADR-0010
- **Date:** 2026-12-08
- **Supersedes:** (none)
- **Superseded by:** (none)

## Context

With the default `REGISTRY_ANONYMOUS_PULL=true`, `GET /v2/` answered an anonymous
`200`. Docker's legacy client (the overlay2 image store) attaches stored credentials
only after this ping answers `401` with a challenge, so after `docker login` the
following `docker push` failed with `unauthorized` (the blob upload `POST` got
`401` and Docker did not retry with credentials), and `docker login` reported
success for any password. With `REGISTRY_ANONYMOUS_PULL=false` the push worked.
The fix changes documented behavior (the ping and anonymous `docker pull`), so
ADR-0003 requires an ADR, a release-note entry and a migration note.

Options considered:

1. Remove `GET /v2/` from the anonymous endpoints, so the ping always answers
   `401` + `WWW-Authenticate: Basic realm="Registry"` to a request without
   credentials. Smallest change; also makes `docker login` verify the password.
2. Add a Bearer token endpoint (Docker token auth) so anonymous clients get an
   anonymous token. Keeps anonymous `docker pull` for every client, but is a new
   authentication design (estimated 150+ lines plus a security review).
3. Document the problem only (operators set `REGISTRY_ANONYMOUS_PULL=false` to
   push). Leaves the default install broken for push.

## Decision

Option 1 (owner decision, 2026-12-08). `V2::BaseController` no longer lists
`base#index` among the anonymous endpoints, and any request that sends an
`Authorization` header is verified even on an anonymous endpoint (invalid
credentials get `401`). Implemented in `127e2db` and `72eeba1` (PR #80).

## Consequences

- Positive: `docker login` then `docker push` works with the default settings, and
  `docker login` rejects a wrong password.
- Negative: an anonymous (not logged-in) `docker pull` from Docker with the legacy
  image store fails with `no basic auth credentials`, even with
  `REGISTRY_ANONYMOUS_PULL=true`. Users of that client must `docker login` before
  pulling. Containerd-store Docker, crane and podman were not measured.
- Neutral: anonymous HTTP reads (catalog, tag list, manifests, blobs) without an
  `Authorization` header keep working when `REGISTRY_ANONYMOUS_PULL=true`.
  Monitors and install checks that expected `GET /v2/` → `200` must expect `401`.
  Option 2 remains the path if anonymous `docker pull` for every client is needed.
