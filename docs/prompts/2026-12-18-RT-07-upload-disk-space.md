# RT-07: Document disk space during uploads

Source: `docs/tasks/2026-12-17-runtime-issues-task.md` row RT-07 and common
completion criteria; design: `docs/designs/2026-12-17-runtime-issues-design.md`
sections 5.7, 6, and 7.

## Task

Document upload disk usage in `docs/INSTALL.md`. Change only that file; do not
change code, tests, `CHANGELOG.md`, `README.md`, the design, or the task table.

## Context

Puma first receives a request body in a temporary file, then the upload is
appended to `uploads/<uuid>/data` and copied to a blob temporary file during
finalization (design section 5.7). The measured app temporary directory was
`/tmp`. In the Kamal setup, kamal-proxy also receives the body in a temporary
file in its own container before forwarding it (`docs/INSTALL.md:148-160`).

Design section 6 records measurements from 2026-12-18 using Docker Compose
with Caddy in front, one 1,000,000,000-byte layer, and samples at one-second
intervals. The default setup shares a host filesystem between the container's
`/tmp` and the data volume; the separated setup puts `/tmp` on a separate
`tmpfs` filesystem.

## Decisions

- Add `### Disk space during uploads` immediately after `### Transfer timeouts`
  and before `### Write rate limit` in `docs/INSTALL.md:120-162`.
- Keep the existing Kamal paragraph's words `Keep free disk space on the server
  for the largest layers in flight` unchanged. A phrase pointing to the new
  subsection may be appended at the end of that paragraph. Do not change any
  other existing sentence.
- Describe the app's request-body temporary file in the app container's
  temporary directory (the path Ruby's `Dir.tmpdir` returns; it was `/tmp`
  in both measured setups and can be a different path in an install that
  configures another temporary directory), the data volume's `uploads/<uuid>/data` session file, and the data volume's
  blob temporary file during finalization. Describe the additional kamal-proxy
  temporary file in its own container and state that the Kamal setup was
  `not measured`.
- Report only these measured increases from design section 6, with the exact
  byte values and approximate multiples of the layer size:
  - Default setup, shared filesystem total: 1,923,321,856 bytes (about 1.92
    times the layer size).
  - Separated setup, `/tmp` filesystem: 1,000,001,536 bytes (about 1.00 times
    the layer size).
  - Separated setup, data volume filesystem: 1,872,003,072 bytes (about 1.87
    times the layer size).
- State the measurement date, deployment, layer size, sampling interval, and
  filesystem arrangements from Context alongside the values. The separated
  setup's peaks occurred at different times; do not add them. Cite
  `docs/designs/2026-12-17-runtime-issues-design.md` section 6 as the source.
- State the limitations: peaks shorter than one second can be missed; only one
  upload was measured, so concurrent upload usage was not measured; other host
  writes could not be separated from the measurement.
- Do not give per-location values for the default setup or any figures for the
  Kamal setup, including kamal-proxy's temporary storage. Do not transfer the
  Compose values to Kamal or estimate and add a proxy contribution. Do not add
  recommended figures or settings absent from design section 6.
- Do not add tests: the task document exempts documentation-only work from the
  failing-test-first requirement, and this task changes no behavior. No
  `CHANGELOG.md` entry is needed because user-visible behavior does not change,
  as with RT-08.

## Steps

1. In `docs/INSTALL.md`, insert the new subsection at the location in Decisions
   and document the copy locations, measured values, conditions, and limitations
   specified above.
2. If useful, append only a cross-reference phrase to the existing Kamal
   paragraph; preserve its existing sentences.
3. Run the verification checks. Do not commit or push as part of this task.

## Verification

| Check or command | When | Expected result |
|---|---|---|
| Compare the new subsection in `docs/INSTALL.md` with the upload disk usage table in design section 6 | after edit | The three byte values match the table exactly: 1,923,321,856; 1,000,001,536; 1,872,003,072. |
| Read the new subsection in `docs/INSTALL.md` | after edit | Each value is accompanied by its measured configuration and filesystem arrangement; the date, Compose with Caddy, one 1,000,000,000-byte layer, and one-second sampling are stated. The separated peaks are not added. |
| Read the new subsection in `docs/INSTALL.md` | after edit | No per-location values are given for the default setup and no figures are given for Kamal; per-location values appear only for the separated setup. |
| Read the Kamal description in `docs/INSTALL.md` | after edit | It includes kamal-proxy's temporary storage in its own container and says the Kamal setup was not measured. |
| `git diff --stat de5d5f6` | at the end | Only `docs/INSTALL.md` is changed for the implementation; this instruction document is a new file. |
| `bin/ci` | at the end | Exit code 0. |

Report each command with its exit code.

## Out of scope

- Code changes, changing the default `TMPDIR`, or removing the copy during
  finalization.
- Measuring the Kamal setup or concurrent uploads.
- RT-04 and RT-06.
- Bumping the version.
