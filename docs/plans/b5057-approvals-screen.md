# B-5057: an approvals screen in core

Epic B-5056 ("Agents"). Approvals become part of core ops center. An
installed coding-agent add-on contributes its own cards to the same page,
rather than core embedding its UI.

## What exists

- `AgentActionProposal` with `:approve` / `:reject` (policy, mandatory
  reason, self-approval refused, `approved_by_*` stamping, `:approvals`
  broadcast).
- `ActionDispatch :dispatch`, the only path that executes an approved
  proposal (re-validated server-side; admins may call it).
- `Api.V1.ApprovalsController`: the phone's JSON surface over the same
  proposals and the coding-agent service's gate cards.
- `Integrations.CodingAgent`: gate cards, history, resolve, pulse. Core
  sends its own service credential.
- `POST /api/v1/approvals/notify` already broadcasts on `:approvals`.

There is no web page. Until now the coding-agent service rendered one
itself, reading core over MCP with a borrowed admin token.

## Change

1. **`OpsCenter.Approvals`**: a small context the page uses (and the
   phone controller can later share).
   - `pending/1`, `approved_undispatched/1`: proposals, read as the human.
   - `moot/1`: for alert-triggered proposals, the ones whose alert has
     resolved (bare alert id or `host-updates/<server>/dry-run/alert-<id>`),
     as `%{proposal_id => resolved_at}`.
   - `approve/3`, `reject/3`, `dispatch/2`, `approve_and_dispatch/3`: the
     resource actions and `ActionDispatch :dispatch`, with the human as
     actor. No MCP, no token.
2. **`CodingAgent`**:
   - `resolve_gate/4` sends `actor_email` in the body. The service only
     trusts that over core's credential, so the decision is attributed to the
     human. The phone endpoint uses it too, which makes phone decisions work
     without the legacy credential forwarding.
   - `held_prs/0` and `merge_held_pr/3` (`actor_email` in the body).
3. **`ApprovalsLive` at `/approvals`**, admin-only (`:admin_routes`).
   - Pending proposals: approve / reject (reason required) / approve & dispatch.
   - Approved, not dispatched: dispatch.
   - Moot: reject with a prefilled reason.
   - Add-on sections when the coding-agent service is configured: gate cards
     (approve / deny) and held PRs (merge). If the service is unreachable, a
     banner appears and the native sections are unaffected.
   - It refreshes on the `:approvals` broadcast, and every 15 s while add-on
     cards are showing (they have no broadcast when they time out).
4. **Navigation**: an admin sidebar entry, "Approvals", with a count badge.
   Mission Control's "Approvals waiting" card links to `/approvals`.

## Tests first

- `test/ops_center/approvals_test.exs`: moot detection (both trigger
  formats, unresolved alert, non-alert trigger), approve-and-dispatch runs
  the allow-listed action and stamps the human.
- `test/ops_center_web/live/approvals_live_test.exs`:
  - non-admin is redirected;
  - each section renders;
  - approve needs a reason, reject, approve & dispatch, dispatch;
  - moot reject;
  - gate approve/deny sends `actor_email` with core's bearer;
  - held PR merge;
  - service down shows the banner with proposals still listed;
  - a broadcast refreshes the page.
- Client tests for `actor_email` and the held-PR calls (`Req.Test`).

## Out of scope

- The add-on registry (B-5059) replaces the direct `CodingAgent` lookup later.
- The service-side redirect and token removal (B-5058, done on the add-on side).
