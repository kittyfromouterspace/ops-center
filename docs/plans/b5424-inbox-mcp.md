# B-5424: the inbox as one module, and MCP tools over it

Status: **in progress.** Branch `feat/b5424-inbox-mcp`, stacked on
`feat/b5423-submit` (which is stacked on `fix/b5423-no-mission-readable`).
No migration.

Step 4 of the `ticket-inbox` family.

## One source: `OpsCenter.Planning.Inbox`

Owner direction, 2026-12-27: what waits for a person is two kinds of thing,
and every place that shows or counts them reads one module.

- **Questions** asked of them on a comment (B-78,
  `BacklogActivity :waiting_for_me`).
- **Assigned** tickets, open and not declined (B-5422, `BacklogItem :inbox`).

The two stay separate in the data model. `Inbox.waiting/2` returns both
lists, `Inbox.counts/1` the numbers (questions, pending assignments, their
sum for a badge), `Inbox.sent/1` the caller's open requests. A question on a
ticket that is also assigned to the same person is listed once, under
Assigned, marked `question_waiting`; it is not counted twice.

The MCP tool `my_inbox` is a thin tool over this module. The Inbox page, the
Backlog section, the sidebar badge and Mission Control (B-5425) read the
same functions.

## Tools

Generic actions on `BacklogItem` that return maps, so the response is the
compact row (as `list_backlog`) and never the full body. Each one calls the
resource action with the caller as actor: the policies of B-5422 and B-5423
decide, the tool adds nothing.

| Tool | Who | Returns |
|---|---|---|
| `my_inbox` | any key | `{rows, returned, total, truncated, next_offset, questions, counts}`. Optional `agent`, `state`, `project`. |
| `my_sent` | any key | the same envelope: open tickets the caller requested |
| `send_ticket` | members of the mission, fleet operators | the new ticket's compact row |
| `assign_backlog_item` | admin, requester, current assignee | compact row. `number`, `to`, optional `to_agent`, `note` |
| `unassign_backlog_item` | admin, requester, current assignee | compact row |
| `accept_assignment` | the assignee | compact row. Optional `impact`, `complexity` |
| `decline_assignment` | the assignee | compact row. `reason` required |
| `withdraw_ticket` | the requester, while it needs triage | compact row |
| `list_assignees` | anyone who can see the mission | people of that mission plus platform admins: label, role, agent names from claims of the last 30 days |
| `list_unowned_backlog` | admin | open tickets that were declined, or are unassigned and need triage |
| `triage_backlog_item` | admin | the ticket (AshAi update tool, like the other admin writes) |
| `set_ticket_owner` | admin | `{project, ticket_owner}` |

`withdraw_ticket`, `triage_backlog_item`, `set_ticket_owner` and
`list_unowned_backlog` are not in B-5424. Without them the withdraw, triage
and ticket-owner rules of B-5423 could not be reached at all (there is no UI
yet), and the coordinator asked for the admin listing.

The `:assign` argument `agent` (step 2) is renamed `to_agent`, the name
B-5424 uses.

Compact rows (every listing) gain `requester`, `assignee`,
`assignee_agent`, `assignment_state` and `needs_triage`. The two people are
e-mail labels resolved at read time from the ids (`requester_email`,
`assignee_email` aggregates, unauthorized like `actor_email` on the trail):
whoever may read a ticket may see who asked and who is on it.

`list_backlog` and `search_backlog` take an `assignee` facet: `me`, an
e-mail address, or `none`. An address that matches nobody returns no rows.

## What a mission user's key reaches

- `my_inbox`, `my_sent`: their own tickets, through the read policy.
- `send_ticket`: missions they are owner, admin or member of.
- `list_assignees`: only for a mission they can see; any other slug, real or
  not, gets the same refusal. It returns the members of that mission and the
  platform admins, nobody else.

## Tool classes (`Agent.Policy`)

`my_inbox`, `my_sent`, `list_assignees`, `list_unowned_backlog`: read-only.
`triage_backlog_item`, `set_ticket_owner`: planning writes (admin).
The rest are a new class, `inbox`: writes any key may attempt, decided by
the ticket's own policies, like claims.

## Tests (failing first)

- `test/ops_center/planning/inbox_test.exs`: the module (two lists, the
  merge rule, counts, mission scoping).
- `test/ops_center_web/mcp_inbox_e2e_test.exs`: every tool through
  `POST /mcp`, with the refused cases, for an admin key, a platform user's
  and a mission user's; `tools/list` shows `send_ticket` to a mission user.
- `mcp_tool_surface_test.exs` and `policy_test.exs`: the new class and each
  write's read.

## Docs

`docs/ticketing.md` lists the tools; `tools/ops-planning/SKILL.md` gains an
"Inbox" section.
