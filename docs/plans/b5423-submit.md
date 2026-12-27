# B-5423 (step 3): a mission member sends a ticket

Status: **in progress.** Branch `feat/b5423-submit`, stacked on
`feat/b5422-ticket-assignment` until that is on main. **Has a migration**
(`projects.ticket_owner_id`).

Step 3 of the `ticket-inbox` family. The read scope of B-5423 shipped in
step 1 (`docs/plans/b5423-backlog-read-scope.md`); this is the rest.

## Send: `BacklogItem :submit`

A create action that accepts `title`, `body`, `project` (one mission slug,
required) and optionally `to` / `to_agent`. Everything else is set by the
server: number (allocated), `requester_id` = caller, `needs_triage` = true,
status `open`, impact 3, complexity 3. Scores, status, family, repo and
number are not inputs. `NoSecrets` applies as on `:create`.

Who may submit to a mission:

| Caller | May submit to |
|---|---|
| Fleet operator (admin; a `:user` when `USER_ROLE_SCOPE=fleet`) | any mission |
| Anyone else (`:user` in member scope, `mission_user`) | a mission they are owner, admin or member of; not viewer |

One rule, `OpsCenter.Access.mission_contributor?/2`, wrapped as the policy
check `Access.Checks.MissionContributor`. The ticket says "admins, platform
users and mission users who are a member"; a platform user in member scope
cannot see a mission they are not in, so they need the membership too.

Assignee of a submitted ticket:

1. `to` when given. It must be someone who can be assigned the ticket
   (B-5422 rule, same single refusal message); otherwise nothing is filed.
2. else the mission's ticket owner, when one is set, still active and able
   to read the ticket;
3. else nobody: the ticket is unassigned with `needs_triage`, which is what
   admins look for.

The assignment is a second activity row (`assigned`), `metadata["via"]` is
`"ticket_owner"` for rule 2 and `"action"` for rule 1.

## The ticket owner: `Project.ticket_owner_id`

**Deviation from the ticket and from the step 2 plan.** Both put the owner
in `Project.config`. Reading `EnvBuilder` and `ConfigHash`: every key of
`config` is exported to the guest as an environment variable and is part of
`desired_config_hash`, so setting a ticket owner would push a user id into
the mission's VM environment and trigger a config apply. A project owner can
also write `config` keys with `set_config_key`, and the ticket wants the
owner set by an admin.

So it is a column: `projects.ticket_owner_id` (uuid, null, no foreign key),
in `@operator_only_fields`, written by the admin-only action
`Project :set_ticket_owner`. `OpsCenter.Planning.TicketOwner.set/3` takes an
e-mail address, checks it is an active admin or platform user, and stores
the id. The name decided in step 2 (`ticket_owner_id`, a user id) stands;
only the place changed.

## Triage

`needs_triage` stays a boolean (step 2). It is cleared by
`accept_assignment` (the assignee) or by the new admin action `:triage`
(optional `impact`, `complexity`).

## Requester rights

- **Read:** a mission user also reads tickets they requested or are
  assigned, with trail and claims, even without a membership. Added to the
  read policies from step 1.
- **Comment:** `:comment` is allowed for an admin and for the requester of
  the ticket.
- **Withdraw:** `:withdraw` (optional `reason`), requester only, while
  `needs_triage` is still true. It sets status `deferred`, clears
  `needs_triage` and the assignment, and writes a `withdrawn` activity row.

  Decision: no new `withdrawn` status. A new terminal status would have to
  be taught to every queue filter, the mission page, the status badges and
  the provider sync. `deferred` already means "not now, kept for the record"
  and an admin can reopen or supersede it. The trail says who withdrew.

## Rate limit

30 submits per user per hour (`OpsCenter.RateLimiter`, the Hammer ETS
limiter already used for TOTP and the ingest endpoints), counted after the
policy passes. Over the limit the action is refused with "You have sent 30
tickets in the last hour. Try again later." The number is
`config :ops_center, :ticket_submit_limit`.

## Not in this step

MCP tools (`send_ticket`, a tool to set the ticket owner, the admin triage
listing) are step 4. No UI: the mission page is being reworked elsewhere.

## Tests (failing first)

`test/ops_center/planning/backlog_submit_test.exs`: member submits and sees
it under Sent; viewer and non-member refused; server-set fields cannot be
given; explicit and default assignee; no owner leaves it needing triage;
inactive owner is skipped; rate limit; requester comment and withdraw;
admin triage. `backlog_read_scope_test.exs` gains requested and assigned
tickets. `ticket_owner_test.exs`: admin only, staff user only.

## Docs

`docs/ticketing.md`: "Sending a ticket"; the read table gains requested and
assigned tickets.
