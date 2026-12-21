# B-5106: step-up TOTP for sensitive actions

Owner decisions, 2026-12-21:
- keep the add-on path mount (B-5064 review);
- users without TOTP must set it up before a guarded action;
- a confirmation counts for 10 minutes.

## Why
TOTP is checked once per session. Code acting as the user can then change secrets, roles, fleet keys and the add-on registry without any further prompt. This includes a script on a mounted add-on page driving a same-origin ops center window (docs/addon-mounts-security.md, risks 1 and 3).

## Design
- **Session:** `totp_verified_at` (unix seconds) is set by `TotpController.callback` on every successful TOTP verification, sign-in included.
- **`OpsCenterWeb.StepUp`:** an `on_mount` hook on the authenticated and admin live sessions. It attaches a `handle_event` hook that checks a central map of guarded events per LiveView:
  - **SecretsLive:** save, toggle and delete for secrets and bindings; resolve_secrets;
  - **UsersLive:** create_user, approve_user, reject_user, set_role;
  - **SettingsLive:** revoke_fleet_key, disconnect_github, save, toggle and delete add-ons;
  - **SecurityLive:** create_api_key.
  - TOTP enrolment, viewing and navigation are never guarded.
- **When a guarded event arrives:**
  - TOTP enabled and confirmed within 600 s (`:step_up_window_s`): the event runs;
  - TOTP enabled but stale: the event does not run; redirect to `/totp-verify?step_up=1&return_to=<page>`;
  - no TOTP: the event does not run; a flash points to /security to set it up.
- **`TotpVerifyLive`:**
  - `step_up=1` shows the code form even when the session is already verified;
  - `return_to` must be a local path;
  - the signed 60 s proof carries `return_to`.
- **Back on the page:** the LiveView remounts with the new timestamp. The user repeats the action; it is not replayed automatically.

## Tests (red first)
`test/ops_center_web/step_up_test.exs`:
- stale: refused and redirected, nothing changed;
- fresh: runs;
- no TOTP: refused with the setup notice;
- step-up verify, then callback, then `return_to` with a fresh timestamp;
- an unsafe `return_to` falls back to "/";
- unguarded events are untouched;
- every guarded event exists in its LiveView.
