# B-5393: step-up TOTP on the same page

UI review 2 (family `ui-review-2026-12`).

Branches from `feat/b5392-totp-controller-page` (B-5392): it changes the same
controller and shares its code check. Merge B-5392 first.

## Why

A guarded action (secrets, operators, add-ons and keys in settings, a personal
API key, a mission's source) needs a TOTP code confirmed in the last 10
minutes. When the confirmation is older, the action does not run and the
browser is sent to `/totp-verify?step_up=1`. On the way:

- everything typed is lost (add-on slug, name, URL and token; invite email and
  role; API key label; secret values);
- the user comes back to the first tab of the page;
- the only feedback is "Identity verified", with no hint to repeat the action;
- a role change fires when the select changes, so the select shows the new
  role while the role is unchanged.

On `/security`, enabling 2FA does not refresh the user the page holds. Creating
the first API key in the same visit is refused twice ("Set up two-factor
authentication", then the step-up round trip): three attempts for one key.
Disable and regenerate right after setup check the code against the old user.

## What

1. `OpsCenterWeb.StepUp` asks on the page.
   - A guarded event with a stale confirmation does not run. The hook keeps the
     event and its params in the LiveView process and shows a prompt for the
     code (`OpsCenterWeb.StepUpPrompt.prompt/1`, rendered once by the app
     layout: three lines in `layouts.ex`).
   - `step_up_confirm` checks the code with the same check as sign-in (current
     or previous window, or a backup code; 5 attempts in 5 minutes per user,
     shared with sign-in; `AuthEvent` rows). On success the hook runs the kept
     event once, with its original params, by calling the LiveView's own
     `handle_event/3`. The params never go back to the browser.
   - `step_up_cancel` drops the kept event.
   - The confirmation then holds for this page, for the same 10 minutes. It is
     kept in the LiveView process, not in the session: a LiveView cannot write
     the session cookie. Another page asks again when the session's own
     confirmation (from sign-in) is older than 10 minutes.
   - A user without TOTP: unchanged, the action is refused with the notice to
     set it up. On `/security` itself the notice appears without leaving the
     page.
2. `/totp-verify` loses its step-up mode (`step_up=1&return_to=`): nothing
   links to it any more. It is the sign-in second factor only.
3. The code check moves from `TotpController` to
   `OpsCenter.Accounts.SecondFactor` (rate limit, code or backup code, audit
   event), used by the controller and by the prompt.
4. `/security`:
   - after enabling, disabling or regenerating, the page holds the updated
     user;
   - a code confirmed while setting up 2FA counts as a confirmation for this
     page, so the first API key needs no second code;
   - starting the setup clears the "Set up two-factor authentication" notice;
   - the tab is in the URL (`/security?tab=api_keys`).
5. `/users`: the role select no longer acts on change. It sits in a form with
   a Save button.

## Tests first

`lib/ops_center_web/live_user_auth.ex` and the router are risk paths; the
guarded events are the security boundary here.

`test/ops_center_web/step_up_test.exs` (rewritten around the prompt):

- for every guarded event of every guarded LiveView: with a stale
  confirmation the page stays, shows the prompt, and the LiveView's handler has
  not run (no redirect, no crash, no flash from the handler);
- a correct code runs the kept event once with its params (saving a secret);
- a wrong code leaves the prompt with an error and runs nothing; five wrong
  codes lock, and then a correct one is refused;
- cancel runs nothing; a later confirm with nothing kept runs nothing;
- a second guarded event while the prompt is open replaces the first;
- a fresh confirmation (session, or an earlier prompt on the page) runs the
  event without a prompt; an old one on the page asks again;
- a backup code confirms, once;
- a user without TOTP is refused, as before;
- `step_up_confirm` on an unguarded LiveView is not handled by the hook.

Acceptance, as tests:

- registering an add-on with a stale confirmation completes after one code
  entry, with the values typed before the prompt;
- a user without TOTP enables it on `/security` and creates an API key in the
  same visit, with no further prompt;
- inviting an operator and changing a role complete after one code entry.

`test/ops_center_web/controllers/totp_controller_test.exs`: `step_up=1` no
longer opens the page for a verified session, and `return_to` in the form is
ignored.

## Found on the way

No sign-in audit event is ever written: `AuthEvent.log_event` is called
without an actor and the create policy allows admins only (B-5408). The new
`SecondFactor` writes its four event types (`totp_verified`, `totp_failed`,
`totp_locked`, `backup_code_used`) as a system write, so these are recorded
from this branch on. The other call sites are B-5408.

## Not here

- Tabs in the URL on `/settings`, `/secrets` and the server, VM and database
  pages. With the prompt on the page nothing returns to the first tab any
  more; the pages belong to B-5397 and B-5401.
- Writing the confirmation back to the session, so that one code covers every
  page for 10 minutes. It needs a request outside the LiveView.
- Changes to which events are guarded.
