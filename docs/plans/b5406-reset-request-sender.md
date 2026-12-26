# B-5406: a reset request for an existing account no longer crashes

UI review 15 (family `ui-review-2026-12`).

## Why

On `/reset`, a request for an address that has an account crashes the sign-in
LiveView. `AshAuthentication.Strategy.Password.RequestPasswordReset` matches
`:ok <- sender.send(user, token, opts)`; `SendPasswordResetEmail.send/3` ends
with `Mailer.deliver!()`, which returns the delivery metadata map. The `with`
has no clause for a map and raises `WithClauseError`.

The mail is sent, but the page remounts with an empty form and no notice. For
an unknown address nothing is sent and the page answers normally with the
notice. The two answers differ, so a visitor without an account can find out
which addresses have one.

The magic-link request and the new-user confirmation call senders that end the
same way. Their callers accept any return value as success, so they do not
crash today; they depend on a "backwards compatibility" clause in the library.

A second way to the same difference: `deliver!` raises when the mail provider
refuses the mail. That, too, happens only for an existing account.

## What

1. Tests first (`lib/ops_center/accounts/**` is a risk path):
   - `test/ops_center/accounts/senders_test.exs`
     - `request_password_reset_token` for an existing user returns `:ok` and
       delivers one mail; for an unknown address returns `:ok` and delivers
       none.
     - `request_magic_link`: the same two cases.
     - creating a user delivers one confirmation mail and the sender returns
       `:ok`.
     - each sender returns `:ok` on delivery, and when the mail adapter fails:
       the two request senders still return `:ok` (failure is logged), the
       confirmation sender returns `{:error, :delivery_failed}`.
   - `test/ops_center_web/live/reset_request_live_test.exs`: on `/reset`,
     submitting the form for an existing and for an unknown address leaves the
     LiveView alive and renders the same page (same notice, empty form).
   - `test/ops_center_web/controllers/auth_request_test.exs`: the POST routes
     answer an existing address with the same redirect and notice as an unknown
     one.
2. Senders:
   - a shared `AuthEmail.deliver/1` that calls `Mailer.deliver/1` (no bang),
     returns `:ok` or `{:error, :delivery_failed}`, and logs a failure without
     the recipient address or the link (the link carries the token).
   - `SendPasswordResetEmail` and `SendMagicLinkEmail` return `:ok` in both
     cases. A request action answers a visitor who is not signed in; an error
     only for existing accounts is the same leak as the crash. The operator
     sees the failure in the log.
   - `SendNewUserConfirmationEmail` returns the result. An admin creating an
     operator on `/users` is signed in and must see that the invitation was not
     sent; the library turns the error into `SenderFailed` and the create
     fails.

## Not here

- Reset token lifetime. It is the library default, 3 days. Whether that should
  be shorter is the owner's decision; one line in `resettable do` changes it.
- Response time. An existing account costs a token and a mail delivery, an
  unknown one does not, so the two answers can still differ in time. Closing
  that means sending the mail from a background job (Oban); a separate ticket.
- The look of the sign-in pages (B-5407) and the invitation flow (B-5405).
