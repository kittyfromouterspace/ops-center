# B-5407: one look for every page before the app, with the OpsCenter logo

UI review 16 (family `ui-review-2026-12`).

**Status: approved by the owner on 2026-12-26; implementation on branch
`feat/b5407-auth-pages`.** The decisions under "Decisions" are taken as
recommended. All texts stay drafts for the owner's review before release.

### What changed on `main` since this plan was written

- The four branches under "Order and dependencies" are merged.
- Tab titles are "<label> · OpsCenter" from the root layout (B-5402), so the
  auth pages only set their own label.
- The sidebar account block still says "Disconnect" and its link depends on
  JavaScript; without it the browser lands on the confirmation page. It
  becomes a form that posts, labelled "Sign out" (section 3).
- A used or expired invitation or reset link showed only "is not valid". The
  page for choosing a password now checks the link first and says what
  happened, with a way to ask for a new link.
- The mail footer printed the placeholder instance address; it now prints the
  address the links in the mail use.

### As implemented

- Pages: `OpsCenterWeb.AuthPageController` with templates in
  `controllers/auth_page_html/`, layout `OpsCenterWeb.Layouts.auth/1`.
- Asking for a sign-in link is its own page, `/sign-in/link`.
- "This link no longer works" is one page for reset, invitation, confirmation
  and sign-in links; `AuthController.failure/3` says the same when a form is
  posted with such a link, and names the rule a refused password broke.
- The second-factor page uses the layout too; its heading is "Two-factor
  authentication" in sentence case (docs/glossary.md, rule 2).
- The password strategy does not set `sign_in_tokens_enabled? false` (the
  note under "Order and dependencies" was wrong). The plain
  `POST /auth/user/password/sign_in` route exists either way and is what the
  form uses; the strategy is unchanged.
- Mails: one template through every provider; see `docs/upgrading.md`.

## Why

The pages a person sees before reaching the app do not look like one product.

| Page | Path | Today |
|------|------|-------|
| Sign in | `/sign-in` | Library default card, no logo, two forms with an "Email" field each (password, magic link) |
| Ask for a reset link | `/reset` | Same card; reset and magic link side by side |
| Choose a password | `/password-reset/<token>` | Library default; also the page an invitation leads to (B-5405) |
| Confirm address | `/confirm_new_user/<token>` | "CONFIRM YOUR EMAIL" and one button, no explanation |
| Sign-in link | `/magic_link/<token>` | Library default |
| Second factor | `/totp-verify` | Own themed card (B-5392), no logo |
| Sign out | `/sign-out` | Bare card with a bright blue button |
| Emails | reset, sign-in link, confirmation, invitation | Three plain paragraphs, no branding |

`OpsCenterWeb.AuthOverrides` is empty. The browser title is the same generic
"OPS CENTER // CYBER OPS" on all of them.

## What the library can and cannot do

Checked against `ash_authentication_phoenix` 3.0.0-rc.11 in `deps/`:

- Every route macro (`sign_in_route`, `reset_route`, `confirm_route`,
  `magic_sign_in_route`, `sign_out_route`) takes a `layout:` option, and
  overrides can set the banner image (light and dark), all texts and all CSS
  classes. So logo, card and button style **can** be reached with overrides.
- The password and e-mail inputs take no `autocomplete` value. The library
  sets one only on its own TOTP, OTP and WebAuthn inputs. So the ticket's
  `username` / `current-password` / `new-password` requirement **cannot** be
  met with overrides.
- The pages are LiveViews. Password managers fill LiveView forms less
  reliably than native ones; that was the reason B-5392 made the second
  factor a controller page.
- No per-page heading with an explanatory sentence, and no page title per
  step, without replacing the component.
- With password and magic link both enabled, the sign-in component always
  renders both forms.

## Proposal

### 1. One auth layout

`OpsCenterWeb.Layouts.auth/1`, a function component next to `app/1`:

- the logo `ops-center-mark.svg` and the name "OpsCenter" above the card;
- one card: heading (`h1`), one sentence saying what the page is for and what
  happens next, then the form;
- flash messages inside the card, above the form;
- a footer line with the one sensible way out of each page (for example "Back
  to sign in");
- the existing theme variables, so light and dark both work without new
  colours. The second-factor page keeps its look and gains the logo.

### 2. Own pages for the forms, the library for the work

Controller-rendered pages with native forms that post to the routes the
library already provides under `/auth`. AshAuthentication keeps doing the
authentication, the tokens and the mails; only the rendering changes.

| Page | Path | Heading | Sentence (draft) | Fields and `autocomplete` |
|------|------|---------|------------------|---------------------------|
| Sign in | `/sign-in` | Sign in | "Use the address and password of your OpsCenter account." | email `username`, password `current-password` |
| Ask for a reset link | `/reset` | Reset your password | "Enter your address. If an account exists for it, we send a link to choose a new password." | email `username` |
| Choose a password | `/password-reset/<token>` | Choose your password | "Choose a password for your account. Afterwards you are signed in." | password and repeat `new-password` |
| Confirm address | `/confirm_new_user/<token>` | Confirm your address | "Confirm that this address belongs to you. Afterwards you can sign in." | one button |
| Sign-in link | `/magic_link/<token>` | Sign in | "Continue to sign in with the link from your mail." | one button |
| Second factor | `/totp-verify` | existing ("IDENTITY VERIFICATION") | existing text | code `one-time-code` (already there) |
| Sign out | `/sign-out` | Sign out | "You are signed in as <address>." | one button |

Page titles: "<Heading> · OpsCenter".

"Choose your password" is worded so that it fits both a reset and an
invitation; the invitation mail and the reset mail lead to the same page.

After signing out the person lands on `/sign-in` with "You are signed out".

### 3. Sign-out

The sidebar link already signs out directly since B-5392 (`DELETE
/sign-out`). `GET /sign-out` stays as a page with one button, in the auth
layout: a GET must not end a session, otherwise any link or image on another
site could sign a person out.

### 4. Emails

One template function in `AuthEmail` for all four mails: the name
"OpsCenter" as a styled text header, the sentence, one button with the link,
the link once more as text, the note, and a footer with the instance address.
A plain-text part with the same content stays.

No remote logo image: most mail programs block remote images, an OpsCenter
instance is often not reachable from the public internet, and SVG is not
shown by the common mail programs.

### 5. Tests first

- A controller test per page: the logo, exactly one `h1`, the title, the
  `autocomplete` values, and no library banner.
- Sign in, reset request, choose a password, confirm and sign-in link each
  pass end to end through the new forms, including the second-factor
  redirect for accounts that have one (the cases B-5392 and B-5405 added).
- A wrong password, an unknown address and an expired token answer with the
  same generic messages as today (no account enumeration; B-5406).
- Rate limiting on the auth routes still applies to the new forms.
- `GET /sign-out` does not end the session; `DELETE` does.
- Mail: every template has subject, text and HTML part, the link appears in
  both parts, and nothing from the request is put into the HTML unescaped.

## Decisions for the owner

1. **Own pages or overrides only?**
   Recommended: own pages, as above. Overrides alone are about a day less
   work and give the logo and the styling, but leave the two "Email" fields,
   no `autocomplete` on the password fields, LiveView forms for password
   managers, and no explanatory sentences.
2. **Does the sign-in link (magic link) stay?**
   Recommended: keep it, but off the sign-in page: a link "Email me a sign-in
   link instead" leads to its own small page. The alternative is to switch
   the strategy off, which is a product decision and not a styling one. For
   accounts with a second factor the link already leads to `/totp-verify`.
3. **Visual direction.** Recommended: the app's existing theme (the look of
   the second-factor card), not a separate neutral style.
4. **Name and titles.** "OpsCenter" as written name and "<Heading> ·
   OpsCenter" as title, instead of "OPS CENTER // CYBER OPS", on these pages
   only.
5. **Postmark templates.** Today a deployment on Postmark renders reset,
   sign-in link and confirmation from templates stored in its Postmark
   account, so a branded template in this repository would not reach them.
   Recommended: send the repository's template through every provider, and
   stop using the Postmark aliases. This changes what existing Postmark
   deployments send, so it needs a note in the release notes.
6. **Logo in mails.** Recommended: text header only (reasons above). The
   alternative is a PNG served by the instance.
7. **The texts** in the table above, and the four mail texts (reset, sign-in
   link and confirmation as they are today; invitation as drafted in B-5405).

## Order and dependencies

Builds on four branches that are pushed but not merged:

- `fix/b5406-reset-request-sender` (mail delivery outcome),
- `feat/b5392-totp-controller-page` (second factor as a controller page,
  sign-out link),
- `feat/b5405-invitation-set-password` (invitation mail, redirects after a
  reset),
- `feat/b5393-step-up-in-place` (second-factor check shared by sign-in and
  step-up).

Implementation starts after they are merged, on a branch from the new `main`.
It touches `router.ex`, `auth_controller.ex`, `auth_email.ex` and
`totp_html/new.html.heex`, all of which those branches change.

The password strategy has `sign_in_tokens_enabled? false`, so the library's
sign-in route takes a plain form post; the first failing test pins that down
before anything is built on it.

## Not in this ticket

- Registration: there is no self-registration, accounts come from invitations.
- Translations of the pages.
- The missing sign-in audit events (B-5408).
- Passkeys.
