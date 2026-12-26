# B-5400: one component for secrets that are shown once

UI review 9 (family `ui-review-2026-12`).

## Why

On `/security` two things are shown exactly once: a new personal API key and
the backup codes of the second factor.

- The key's copy button does nothing: it dispatches a `phx:copy` event that
  nothing listens to. "Dismiss" removes the key at once.
- The backup codes are a plain grid, with no copy and no download. "I'VE SAVED
  THESE CODES" drops them; so does a reload at that step.
- Revoked API keys stay in the list for ever.

## What

1. `OpsCenterWeb.OneTimeSecret.card/1`, used for both:
   - the value or values, selectable;
   - **Copy**: a colocated JS hook writes the value to the clipboard
     (`navigator.clipboard`, with the selection-based fallback where that is
     not available) and says "Copied" or that copying failed, in a
     `role="status"` element;
   - **Download** (optional, used for the backup codes): a link with a
     `download` name and the text as a `data:` URL, so it works without the
     hook;
   - dismissing is a form with a required "I have stored it" checkbox. The
     server checks the field as well, so a dismiss event without it keeps the
     secret on the page;
   - while the card is on the page, the hook asks before the page is left:
     the browser's own prompt on reload or close, and a confirmation on a click
     on a link.
2. `/security`:
   - the new API key and the backup codes use the card;
   - `dismiss_new_key` and `confirm_backup_codes` require the acknowledgement;
   - revoked keys are hidden behind "Show revoked (n)".

Texts are drafts for the owner's review.

## Tests first

`test/ops_center_web/live/one_time_secret_test.exs`:

- a new API key is shown in the card: the value, a copy button wired to the
  hook, a status element, no download link;
- dismissing without the acknowledgement keeps the key; with it the key is
  gone;
- backup codes after setting up 2FA: every code, a copy button, a download
  link whose `data:` URL holds exactly the codes;
- leaving the backup-code step without the acknowledgement keeps the codes;
- revoked keys are hidden until "Show revoked" is pressed, and the count on
  the button is right.

The hook itself (clipboard, leave warning) has no automated test: the repo has
no JavaScript test setup. It needs a check in the browser.

## Not here

- Surviving a lost connection. When the LiveView reconnects it mounts anew and
  the secret is gone; the user then creates a new key or regenerates the codes.
  Keeping a secret across a reconnect means storing it somewhere, which is
  what "shown once" avoids.
- Fleet keys and add-on tokens in Settings (B-5401 slims that page).
- Deleting revoked keys.
