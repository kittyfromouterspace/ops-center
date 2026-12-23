# B-15: generated SECRET_KEY_BASE too short for Phoenix

## Problem
`ProvisionWorker` generates every secret with 32 random bytes, Base64 without
padding: 43 characters. Phoenix's cookie session store requires a
`secret_key_base` of at least 64 bytes. It raises on every response that writes
the session, such as a login. Existing secrets are reused forever, so
re-provisioning keeps the short key.

## Change
- `secret_key_base` gets its own generator: 64 random bytes, Base64 without
  padding = 86 characters.
- `ensure_project_secrets/2` replaces an existing `secret_key_base` shorter
  than 64 bytes with a new one. It logs that it did, but never the value.
  Rotating the key only invalidates existing session cookies, and a too-short
  key could not have issued any.
- Every other secret is unchanged and still never rotated.

## Rollout
Released code fixes new projects, and existing ones on their next
re-provisioning. For a project already broken now, the owner sets a new value
(at least 64 characters) on the secrets screen, then restarts the project.
The value never passes through a chat or a ticket.

## Tests
- A new project's `secret_key_base` is at least 64 bytes.
- An existing 43-character one is replaced by one of at least 64 bytes, and
  the binding stays.
- An existing key of 64 bytes or more is kept unchanged.
- The other secrets are never rotated.
