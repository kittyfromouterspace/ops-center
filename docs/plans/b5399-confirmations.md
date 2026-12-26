# B-5399: confirmations, clear errors, deactivate a user

Ticket: UI review 8. Branch `feat/b5399-confirmations`.

## Scope

1. **Deactivate a user** (authorisation risk path, tests first).
   - New status `:deactivated` on `OpsCenter.Accounts.User` and a
     `:deactivate` action, admin only. Refused for the acting admin
     themself and for the last active admin.
   - A deactivated user loses: browser sessions (stored tokens revoked, live
     sockets closed, and every mount checks the status), API keys and
     MCP/API access, OAuth refresh, and sign-in by password, magic link or
     password reset.
   - "Reactivate" brings the account back (`approve_user`); API keys stay
     revoked.
2. **Users page**: confirmed role change with a flash, confirmed reject and
   deactivate, no crash in the invite path, field error on the invite form,
   and the invitation state derived from "no password chosen and never
   confirmed" instead of confirmation alone.
3. **Confirmations** naming the target before every destructive or
   disruptive event in the ticket: server drain / bring online, VM start /
   stop / restart, run backup, secret and environment variable disable,
   backlog supersede / defer / reopen, approvals approve and dispatch /
   merge, notification reset, dismissing a new API key. Only the actions
   valid for the current status are shown (server, VM).
   - `ops_center_ui` on main is 1.1.0, so there is no shared dialog yet. The
     confirmation is the browser confirm through `data-confirm`, which is
     what the 1.2.0 `<.button confirm=...>` renders too, so the swap is
     mechanical. It runs in the browser before the event is sent, so it is
     always before the step-up prompt and does not touch the kept event.
4. **Errors**: one helper, `OpsCenterWeb.ErrorMessage`, turns an error into
   a sentence; no `inspect` in flashes on the pages touched here. Bang calls
   in the touched event handlers are replaced.

## Left to other tickets (overlap)

- `drift_live.ex`, `incident_live.ex`, validation of mission config,
  bindings, backlog and cron forms: B-5396.
- `settings_live.ex`: B-5401. Sign-in pages: B-5407. Navigation and
  role-aware UI: B-5397, B-5398.

## Order

1. This plan.
2. Failing tests for deactivation (sessions, API keys and MCP, password,
   magic link, reset, self, last admin), then the implementation.
3. Failing tests for the Users page, then the page.
4. Failing tests for the error helper and the confirmations, then the pages.
5. Gate, push, attest.

## Tests

- `test/ops_center/accounts/user_deactivate_test.exs`
- `test/ops_center_web/live/users_live_deactivate_test.exs`
- `test/ops_center_web/error_message_test.exs`
- `test/ops_center_web/live/confirmations_test.exs`
- `test/ops_center_web/step_up_test.exs` keeps passing (replay unchanged).
