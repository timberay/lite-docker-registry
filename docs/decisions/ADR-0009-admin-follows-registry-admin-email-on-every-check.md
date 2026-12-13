# ADR-0009: Global admin follows `REGISTRY_ADMIN_EMAIL` on every check

- **Status:** Accepted
- **Date:** 2026-12-13
- **Supersedes:** (none)
- **Superseded by:** (none)

## Context

The global admin (break-glass: write to and delete any repository) was stored in
`users.admin`, set only when the user row was created at the first sign-in
(review item AUTH-01). Setting `REGISTRY_ADMIN_EMAIL` after that user's first
sign-in never made them admin. Changing it to another email left the previous
admin with break-glass on the web and on their existing PATs, and nothing in the
code or the docs could take it away. The README documented the old behavior
("granted on first sign-in"), so ADR-0003 applies.

Options considered:

1. Sync `users.admin` with the setting at each sign-in.
2. Compare the user's email with the setting every time admin is checked.
3. Sync every user's `users.admin` with the setting at boot.
4. Keep the column and document a manual grant and revoke procedure.

Option 1 never revokes from a previous admin who does not sign in again, and
PATs work without a sign-in.

## Decision

Option 2 (owner decision, 2026-12-13). `User#admin?` compares the user's email
with the current `REGISTRY_ADMIN_EMAIL` on every call, case-insensitively and
without trimming whitespace (the comparison `User.admin_email?` already used).
Only ASCII letters are case-folded; non-ASCII letters must match exactly.
Every admin check (`RepositoryAuthorization#authorize_for!`, which serves the
web and the V2 API) goes through it. An unset or blank setting means no admin.

The check fails closed when the match is not trustworthy:

- The user must have a primary identity, and every identity linked to the user
  must carry the configured email. A sign-in whose new email another user
  already holds leaves `users.email` at the old address (`Auth::LoginTracker`),
  and a new identity signing in with that old address is then attached to the
  same user. PATs authenticate as the user, so without this rule the moved
  identity's existing PATs would gain admin. An admin with several identities
  on the same address is unaffected.
- If more than one account matches the setting ignoring case, no one is admin.
  `users.email` uniqueness is case-sensitive, so existing data can hold such
  accounts.

Only a user whose email matches pays for the extra queries: reading the emails
of the user's identities and one count over `users` (`LOWER(email)` cannot use
the email index).
A change takes effect on the first request after the app loads the new value
(on the Compose path the container must be recreated with `docker compose up -d`;
`docker compose restart` keeps the old value; with Kamal, `kamal deploy`), on the web and on existing PATs, with no
new sign-in. Only global admin moves: repository owner and member roles are
judged as before.

`users.admin` stays in the schema but is no longer read, and sign-up no longer
writes it (new rows keep the default `false`). Dropping the column is left out
to keep the change minimal.

## Consequences

- Positive: setting or changing `REGISTRY_ADMIN_EMAIL` grants or revokes
  break-glass without anyone signing in, including on PATs issued before the
  change.
- Negative: an account flagged admin in the console (`users.admin = true`) is no
  longer admin unless its email matches the setting, and there can be at most
  one admin. If accounts differing only in email case match the setting, or the
  named account has an identity on another address, there is no admin until the data is fixed.
  `users.admin` values in existing databases are now misleading.
- Neutral: an install whose admin is the account named by the setting, the
  documented setup, sees no change. Not a breaking change of the documented
  interface; the release notes still list the console-flag case as an upgrade
  check.
