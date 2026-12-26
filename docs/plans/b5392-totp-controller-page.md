# B-5392: the second factor is a controller page

UI review 1 (family `ui-review-2026-12`).

## Why

`/totp-verify` is a LiveView. Its code form has `phx-submit` only: no `action`,
no `method`, no CSRF token. A password manager that fills and submits before
the socket has joined makes the browser send `GET /totp-verify?code=NNNNNN`.
The page comes back empty and the one-time code is in the URL, the browser
history and the access log. This is why 1Password often fails at this step.

Because a LiveView cannot write the session, a correct code today goes through
a second request: the LiveView signs a 60 second proof and redirects to
`/totp-callback?proof=…`, which sets the session flags.

Found in the browser test on the ticket:

- the code field has no focus after the redirect from sign-in;
- a code from the previous 30 second window is refused, so a code read a few
  seconds before the window ends fails;
- "Disconnect" in the sidebar opens a page that asks "Are you sure you want to
  sign out?" instead of signing out.

## What

1. `GET /totp-verify` and `POST /totp-verify` on `TotpController`, in the
   `:browser` pipeline (session, CSRF, `RequireTotpVerified`).
   - `new`: no user → `/sign-in`; user without TOTP, or a verified session that
     is not a step-up → `/`; otherwise the page. A `code` in the query string is
     ignored.
   - The page has two plain forms, `method="post"`, each with the CSRF token:
     the authenticator code (`autocomplete="one-time-code"`,
     `inputmode="numeric"`, `autofocus`) and, under a `<details>` element, the
     backup code. No JavaScript is needed for either.
   - `create`: counts the attempt (5 in 5 minutes per user, as today), checks
     the code or the backup code, writes `totp_verified` and `totp_verified_at`
     to the session and redirects. A wrong code renders the page again with
     status 422 and the number of attempts left. `AuthEvent` rows as today
     (`totp_verified`, `totp_failed`, `totp_locked`, `backup_code_used`).
   - Where to go afterwards: for sign-in, the `return_to` parked in the session;
     for a step-up, the `return_to` form field. Both pass
     `StepUp.safe_return_to/1` (local paths only), else `/`.
   - Step-up keeps its address: `/totp-verify?step_up=1&return_to=<page>`.
     B-5393 replaces it later.
2. Remove `TotpVerifyLive`, `GET /totp-callback`, the signed proof and the
   `/totp-callback` exemption in `RequireTotpVerified`. With the controller
   writing the session there is nothing left that mints or accepts a proof.
3. `TOTP.valid_code?/2` accepts the current and the previous 30 second window.
   It is also used when setting up, disabling and regenerating TOTP on
   `/security`.
4. Found while writing the tests: `BackupCode.use_code` could not run (an
   atomic update without a primary read action), and the LiveView ignored its
   result. A backup code was accepted and never marked as used, so it worked
   any number of times. The action gets a primary read and matches unused
   codes only; the controller refuses the code when marking it fails.
5. The sign-out link on the page is a form that sends `DELETE /sign-out`. The
   sidebar "Disconnect" link gets `method="delete"` (one line in `layouts.ex`).

## Tests first

`lib/ops_center_web/router.ex` and `plugs/**` are risk paths.

`test/ops_center_web/controllers/totp_controller_test.exs`:

- the page: a POST form to `/totp-verify` with a CSRF field and
  `autocomplete="one-time-code"`; a second POST form for the backup code;
- `GET /totp-verify?code=<valid code>` does not verify the session;
- a correct code verifies the session, sets `totp_verified_at` and goes to the
  parked `return_to`; a code from the previous window is accepted; a code two
  windows old is not;
- a wrong code leaves the session unverified, and after five wrong codes a
  correct one is refused;
- a backup code works once;
- step-up: a verified session gets the page, a correct code goes to
  `return_to`; `//evil.example`, `/\evil.example` and `https://evil.example` go
  to `/`;
- no user → `/sign-in`; a user without TOTP cannot verify anything;
- `/totp-callback` no longer exists.

`test/ops_center_web/plugs/require_totp_verified_test.exs`: a half-authenticated
session is sent to `/totp-verify` from a LiveView route and from `/nav` as well.

## Not here

- The sign-in page itself (`autocomplete="username"` / `"current-password"`,
  product name and logo, whether the magic-link form stays). The fields are
  rendered by AshAuthentication's components, which take no `autocomplete`
  option, so this needs our own sign-in page. It goes into the B-5407 proposal.
- Refusing a code that was already used in its window. NimbleTOTP supports it
  (`since:`), but it needs a "last code used at" column on the user.
- Step-up in place (B-5393).
- The look of the page: it keeps the markup of the LiveView it replaces.
