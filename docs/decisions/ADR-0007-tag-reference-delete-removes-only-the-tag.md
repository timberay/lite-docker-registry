# ADR-0007: A tag-reference manifest DELETE removes only that tag

- **Status:** Accepted
- **Date:** 2026-12-10
- **Supersedes:** (none)
- **Superseded by:** (none)

## Context

`DELETE /v2/<repo>/manifests/<tag>` resolved the tag to its manifest and deleted
the manifest together with every tag on it (review item INT-06). Deleting `v1`
of an image also tagged `latest` deleted `latest` and the image. The OCI
distribution spec ("Deleting tags") defines a tag-reference delete as removing
the tag only. The old behavior was the recorded contract (`TEST_PLAN.md`
UC-V2-006), so ADR-0003 applies.

## Decision

Owner decision, 2026-12-10. A tag reference deletes only that tag and records
one `TagEvent(action: "delete")`; only that tag's protection is judged
(`409 DENIED` when protected). A digest reference keeps deleting the manifest
and all its tags (any protected tag refuses the whole delete). The manifest left
without tags follows ADR-0006: it stays pullable by digest for 24 hours, then GC
deletes it. Both paths run under the repository lock in one transaction.

## Consequences

- Positive: a tag delete no longer deletes other tags or the image, matching
  the spec and the Web UI tag delete.
- Negative: a client that deleted images by tag no longer frees them: the image
  stays until GC, and stays indefinitely if another tag still points to it.
  **Migration:** delete images by digest (`DELETE /v2/<repo>/manifests/sha256:…`;
  the digest is in the `Docker-Content-Digest` header of a manifest `GET`/`HEAD`).
- Neutral: response codes are unchanged (`202`, `404 MANIFEST_UNKNOWN`, `409`).
