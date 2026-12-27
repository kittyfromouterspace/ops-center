# B-5423 (step 1): backlog reads scoped to the caller's missions

Status: **in progress.** Branch `fix/b5423-backlog-read-scope`, off
`origin/main` (b3f3485). Security fix only; the `:submit` action, the ticket
owner and the rate limit from B-5423 follow on `feat/b5423-submit`.

Part of the `ticket-inbox` family (B-5422, B-5423, B-5424).

## Problem

A `mission_user` key reads the whole backlog. The read policies of
`BacklogItem`, `BacklogActivity`, `BacklogClaim` and `BacklogItemProject`
allow admin, user and mission_user with no filter. B-5398 hides `/backlog`
from mission users in the web UI only; over MCP the same key lists, searches
and fetches every ticket of every mission, with its activity trail and
claims.

Two more paths found while reading the code:

- `claim_backlog_item`, `release_backlog_item` and
  `mark_backlog_implemented` fetch the ticket with `authorize?: false` and
  answer with its title, status and the other claimants (label, branch,
  note). Numbers are sequential, so a mission user can walk the queue with
  them. `mark_backlog_implemented` also flips the status of any ticket.
- The compact listings (`:queue`, `:archive`, `:find`, `:soak_queue`,
  `:graduation_queue`, `:forked_queue`) pass the actor to their inner read
  (`SummaryPage.page/5`), so they follow the read policy. No bypass; a test
  pins it.

The backlog is not served by the JSON API (`/api/v1`); MCP and the LiveViews
are the only surfaces.

## Rule

**A mission user reads a ticket only when it is linked to a mission they are
a member of.** Any membership role counts, viewer included. A ticket with no
mission is not readable by a mission user. Admins and platform users are
unchanged.

The same rule decides the ticket, its activity trail, its claims and its
mission links, so they cannot drift apart.

### Changed 2026-12-27: tickets with no mission are readable

Owner decision, 2026-12-27: "mission users may read non-mission backlogs".
Branch `fix/b5423-no-mission-readable`. The rule is now:

**A mission user reads a ticket when it has no mission, or is linked to a
mission they are a member of.** A ticket linked only to other missions stays
hidden. One clause, `not exists(projects, true)`, on the read policy of
`BacklogItem`, `BacklogActivity` and `BacklogClaim`; the listings and the
claim lookups follow because they read through that policy.
`BacklogItemProject` is unchanged: a link row always has a mission.

Writes stay as they are. A mission user cannot edit, comment on or ship any
ticket. Chosen for the claim tools:

- `claim_backlog_item` and `release_backlog_item` follow the read rule, so a
  mission user can claim a ticket with no mission. A claim reports the
  caller's own work and shows nothing they cannot read.
- `mark_backlog_implemented` flips the ticket's status. For a mission user
  it works on a ticket of one of their missions (as since step 1) and is
  refused on a ticket with no mission, with a message that says so.

This also answers the open read-policy question in B-5431. The rule text
and the design below describe the first version.

## Design

- `OpsCenter.Access.backlog_staff?/1`: admin, user, or a key flagged
  `agent_principal`. A policy check `Access.Checks.BacklogStaff` wraps it.
- Read policy on the four resources:
  `authorize_if BacklogStaff`, then the membership filter in the idiom the
  domain already uses (`Database`, `Alert`):
  `exists(projects.memberships, user_id == ^actor(:id))`, reached through
  `backlog_item` on activity and claim rows.
- `BacklogClaim` generic actions: for an actor who is not backlog staff the
  ticket is fetched with the actor, so the read policy decides. A ticket the
  caller may not read answers "no backlog item B-NNN", the same as a number
  that does not exist. Staff keep the privileged fetch, so claims by staff
  and agents are never refused, as before.
- `MissionProgress` (the mission page) keeps its `authorize?: false` reads:
  it reads one mission's tickets after `require_project_access/2`.

No migration.

### Deviation from the ticket: agent keys

The ticket says every mission user is scoped. The code models the ops
agent's key as `platform_role: :mission_user` with `agent_principal: true`
(`backlog_claim_test.exs`, `action_proposal_readback_test.exs`: "the
ops-agent key is deliberately non-admin"). That key files findings with no
mission, reads them back and claims tickets across the queue. Scoping it
would cut the ops agent off from the backlog on merge.

So a key flagged `agent_principal` reads like staff. Only an admin can set
the flag (`User.set_agent_principal`). **Owner to confirm**; removing the
exemption is one clause in `Access.backlog_staff?/1`.

### B-78 (ask on ticket), landed on main while this was in flight

`BacklogActivity :waiting_for_me` and the `item_number` / `item_title`
aggregates are reads on the activity trail, so the same policy filter covers
them; a test pins `:waiting_for_me`. `:comment_from_page` is an update and
stays admin only.

### Not changed

- A `:user` in member scope (`USER_ROLE_SCOPE=member`, the default) still
  reads the whole backlog, as the ticket asks. `OpsCenter.Access` treats
  that role as a tenant elsewhere.
- "Plus tickets they requested or are assigned" (B-5423) needs the
  requester and assignee from B-5422; it lands with `feat/b5423-submit`.
- Backlog text is also ingested into agent memory
  (`BacklogMemoryWorker`); who can search that collection is not part of
  this fix and was not audited.

## Tests (failing first)

- `test/ops_center/planning/backlog_read_scope_test.exs`: a mission member,
  a ticket of their mission, a ticket of another mission and a ticket with
  no mission. Every read action, every compact listing, activity
  (`:read`, `:for_item`, `:for_number`, `:recent`), claims (`:read`,
  `:live`, `:for_item`), mission links, and the three claim actions. Admin,
  user and agent key unchanged.
- `test/ops_center_web/mcp_backlog_read_scope_e2e_test.exs`: the same
  through `POST /mcp` with a mission user's API key.
- Existing tests that encode the old rule are updated
  (`backlog_write_gate_test.exs`; the agent key in `backlog_claim_test.exs`
  gains `agent_principal: true`).

## Docs

`docs/ticketing.md` gains a "Who can read a ticket" section;
`docs/web-interface.md` access notes if they mention the backlog.
