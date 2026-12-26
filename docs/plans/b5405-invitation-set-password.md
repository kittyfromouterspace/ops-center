# B-5405: an invited operator chooses a password

UI review 14 (family `ui-review-2026-12`).

Branches from `fix/b5406-reset-request-sender` (B-5406): the invitation mail
uses its `AuthEmail.deliver/2`. Merge B-5406 first.

## Why

An admin adds an operator on `/users`. The page creates the account with a
random password that nobody ever sees, approves it, and the operator gets the
"confirm your email address" mail. That link signs them in, but they have no
password: "Change password" asks for the current one, and after the session
ends only "Forgot your password?" or a magic link gets them back in. Nothing
says so. The form speaks of a "temporary passphrase" that is never
communicated.

## What

1. `User.invite` (create, admin only): takes the email, stores no password
   (`hashed_password` stays empty, so there is nothing to sign in with), and
   after the insert mints a password reset token and sends the invitation mail.
   If the mail cannot be delivered the action fails and no account is created.
2. `User.resend_invitation` (update, admin only): a new token and mail, allowed
   while the address is unconfirmed (`confirmed_at` is empty, which is the case
   until the operator has used an invitation or reset link).
3. The invitation mail links to `/password-reset/<token>`, the existing
   "choose a new password" page. `reset_password_with_token` already confirms
   the address (`auto_confirm_actions`), revokes the token after use, and the
   token expires after the reset lifetime (3 days).
   - `SendInvitationEmail` builds it through `AuthEmail` with its own subject
     and text, for every provider. It does not use a Postmark template, so no
     deployment has to create one first.
   - The confirmation sender sends nothing for the `:invite` action: one mail,
     not two.
4. After a password reset, a user without two-factor authentication lands on
   `/security` with a notice to set it up (sensitive actions require it).
   Everyone else goes where they went before.
5. `/users`:
   - the invite form says what happens ("sends an invitation by email; the
     operator chooses a password through the link"), no "temporary passphrase";
   - the notice after inviting names what was sent, or says that the mail could
     not be sent;
   - "Resend invitation" on operators whose address is unconfirmed. It is a
     step-up guarded event like `create_user`.
6. Found while reading `AuthController.success/4`: following an email
   confirmation link signs in a user who has TOTP enabled with
   `totp_verified: true`, without asking for a code. The link is only minted
   when an account is created, but it stays valid for 3 days, in which the
   operator may have enabled TOTP. A TOTP user is sent to `/totp-verify` after
   confirming, like after any other sign-in.

Texts in the mail and on the page are drafts for the owner's review.

## Tests first

`lib/ops_center/accounts/**` is a risk path.

`test/ops_center/accounts/invitation_test.exs`:

- `invite` by an admin creates the account without a password and delivers
  exactly one mail, the invitation, to that address; no confirmation mail;
- `invite` by a non-admin and without an actor is forbidden;
- with a failing mail provider `invite` returns an error and creates nothing;
- the invited account cannot sign in with any password;
- the link's token sets a password, confirms the address, and password sign-in
  works afterwards;
- the token works once;
- an expired token is refused;
- a token for one invited operator does not change another one's account;
- `resend_invitation` sends a new mail; it is refused once the address is
  confirmed, and for a non-admin.

`test/ops_center_web/live/users_invite_test.exs`: inviting from `/users` sends
the invitation and shows the notice; a failed delivery shows the error and
creates no operator; "Resend invitation" is shown only for unconfirmed
operators and sends a mail; with a stale step-up confirmation neither runs.

`test/ops_center_web/controllers/invitation_flow_test.exs`: POSTing the token
with a new password signs the operator in and redirects to `/security`; a
user with TOTP who resets a password is sent to `/totp-verify`; a TOTP user
following a confirmation link is sent to `/totp-verify` and the session is not
verified.

## Not here

- A separate "accept invitation" page with its own wording and look. The
  reset page says "reset"; B-5407 themes the sign-in pages and can rename it.
- Deactivating an operator and confirmations on `/users` (B-5399).
- Revoking earlier invitation tokens when one is resent. A token is revoked
  only when it is used, so earlier links stay valid until they expire. Using
  any of them sets the password once; the others then still work as reset
  links until they expire.
- Role change on `/users` (B-5393).
