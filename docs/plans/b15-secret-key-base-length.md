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
- An existing `secret_key_base` shorter than 64 bytes is NOT replaced
  automatically. Besides the cookie session, the key backs `Phoenix.Token`
  (API, invite and reset tokens), signed or encrypted values and any app data
  encrypted with a key derived from it. A silent rotation could break those
  for an app that works today. `ensure_project_secrets/2` logs a warning that
  names the secret and its length, never the value.
- No secret is ever rotated.

## Rollout
Released code fixes new projects. For an existing project, the owner sets a
new value (at least 64 characters) on the secrets screen when the app can take
it, then restarts the project.
The value never passes through a chat or a ticket.

## Tests
- A new project's `secret_key_base` is at least 64 bytes.
- An existing 43-character one is kept, and a warning names it without its
  value.
- An existing key of 64 bytes or more is kept unchanged.
- The other secrets are never rotated.
