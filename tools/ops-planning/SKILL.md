---
name: ops-planning
description: Read and manage the ops_center planning backlog (B-NNN tickets) and incidents over the ops_center MCP server, from any repo. Use when filing/updating/shipping a backlog ticket against ops_center, searching the queue, checking what other projects (example_app, other_app, ops_center) are working on, or reading incident reviews — without a checkout of the ops_center repo.
---

# ops_center planning (over MCP)

This skill drives the **ops_center planning store** through its MCP server. The
backlog, incidents, and project decisions live in ops_center's database (the
source of truth); you reach them through MCP tools, not files. This is how
collaborators on `example_app`, `other_app`, and other fleet projects — and
their agents — get visibility into the shared queue without cloning ops_center.

If the planning MCP tools are **not** available in this session, the MCP server
isn't configured. Tell the user to run the setup script
(`scripts/ops-planning-setup.sh` from ops_center, or the one their admin gave
them) and restart Claude Code. Do not fall back to editing local files — this
repo has no `docs/backlog/`.

## Tools

Read (any valid key):
- `list_backlog` — the active queue, leverage-sorted (impact desc, complexity asc).
  Returns **compact rows** in an envelope: `{rows, returned, total, truncated,
  next_offset, limit, offset}`. Rows carry number/title/scores/status/family,
  who is on it, `comment_count`, and `body_bytes` — but **not** the body. Check
  `truncated` and page with `offset`; the default page is 50 of however many
  are open
- `backlog_history` — shipped/archived tickets, same envelope
- `get_backlog_item` — one ticket by its `B-NNN` number, full body, plus
  `comments` (every note anyone wrote on it, newest first, each with
  `actor_email` + `inserted_at`) and `comment_count`
- `backlog_activity` — one ticket's full trail by `B-NNN`: comments, the ship
  narrative, supersede/defer reasons, status flips, claim/release bookkeeping.
  Optional `action` facet to narrow to one verb (e.g. `commented`). This is how
  you read what somebody else said about a ticket
- `search_backlog` — free-text (title/body/number) + `status` / `project` /
  `family` facets. Same compact envelope as `list_backlog`; `total` is the real
  match count, so you can tell a narrow hit from a truncated flood
- `list_incidents`, `unreviewed_incidents` — post-incident reviews

Inbox (any valid key; the ticket decides who may do what):
- `my_inbox` — what is waiting for you: tickets assigned to you (same
  envelope as `list_backlog`), plus `questions` asked of you on a ticket and
  `counts`. **Call it at session start with your `agent` name**, then
  `claim_backlog_item` on what you take: a claim by the assignee accepts
- `my_sent` — open tickets you requested, with assignee and state. A declined
  ticket shows here
- `send_ticket` — send a ticket to a mission you are a member of: `title`,
  `project` (mission slug), optional `body`, `to` (e-mail or `me`),
  `to_agent`. The server sets number, scores and status. Without `to` it goes
  to the mission's ticket owner, or waits for an admin
- `list_assignees` — who a ticket of a mission can be assigned to
- `assign_backlog_item` / `unassign_backlog_item` — admin, the requester or
  the current assignee. Advisory: it never blocks a claim
- `accept_assignment` / `decline_assignment` — the assignee only; decline
  needs a `reason`
- `withdraw_ticket` — the requester, while the ticket still needs triage
- admin only: `list_unowned_backlog` (declined, or unassigned and needing
  triage), `triage_backlog_item`, `set_ticket_owner`

Write (admin key only — a `user`/`mission_user` key gets a permission error).
**All of these take the ticket's `number` (B-NNN), not its UUID:**
- `create_backlog_item` — file a ticket. **`project_slugs` is required**: the
  slug of each mission the ticket is about, at least one. **Omit `number`** and the server
  allocates the next one and returns it
- `update_backlog_item` — edit fields
- `ship_backlog_item` — mark shipped (requires a narrative `summary`)
- `supersede_backlog_item` — supersede by another (`superseded_by` = B-NNN)
- `comment_backlog` — append an audit note; the requester may also comment
  on their own ticket (read notes back with
  `get_backlog_item` or `backlog_activity`; a comment nobody can read is worse
  than no comment)

## Conventions (enforced server-side, but follow them)

- **Number:** `B-NNN`, and **the server allocates it — do not work it out
  yourself.** Leave `number` out of `create_backlog_item` and the next number
  comes back in the response.

  This used to say "fetch the current max via `list_backlog` +
  `backlog_history`". That instruction could not work: `list_backlog` is
  leverage-sorted (`impact desc, complexity asc, number asc`), so the highest
  numbers sort *last* and the page cap cut them off. Measured on 2026-07-29
  against 370 open tickets, the highest number visible that way was B-785 while
  the real maximum was B-799 — so an agent following the instruction correctly
  proposed a number that was already taken. Pass `number` explicitly only when
  you are deliberately choosing one (an import or a backfill).
- **Scores:** impact `I=1..5`, complexity `C=1..5`. Be honest; `I=5` is reserved
  for active/imminent production risk or closing a recurring incident class.
- **Mission (required):** `project_slugs` is required on `create_backlog_item`:
  the mission(s) the ticket concerns, e.g. `["example_app"]`, or
  `["ops_center","example_app"]` for a cross-cutting ticket. A ticket with no
  mission is refused, because it would be readable by every signed-in user;
  the mission is what keeps a ticket to its members. It also scopes
  per-project views and memory. Tickets filed before this rule keep working.
- **Family:** the epic/scoping-project slug (e.g. `meili-sharded-serving`), if
  it belongs to one.
- **Shipping:** `ship_backlog_item` requires a `summary` — the shipped-log
  narrative written for the reader debugging at 2 AM: what shipped, the
  mechanism, commit SHAs, deployment status. This is the institutional-knowledge
  step; don't skip it.
- **Body:** full markdown — `## Problem`, `## Proposed fix`, `## Acceptance
  criteria`, `## Notes`. Never paste a secret (key/token/password) into a
  ticket; the server rejects it.

## Modes

- `add <title/description>` → propose scores + a body, then
  `create_backlog_item` **without a number** (the server assigns it and returns
  it; say which number it got).
- `ship B-NNN <what happened>` → `ship_backlog_item` with the narrative summary.
- `supersede B-NNN by B-MMM` → `supersede_backlog_item`.
- `search <query>` / no args → `search_backlog` / `list_backlog`; summarize the
  top-leverage open items and anything `implemented_local` (owed a deploy).

The full process doc (rubric, why) lives in ops_center at
`docs/backlog/README.md` and the project decision records under
`docs/backlog/history/projects/` — fetch a ticket's body for the detail.
