# Ticketing providers (B-4730)

OpsCenter's backlog is a **projection**. The `B-NNN` alias is always
allocated locally — it is the stable key for git trailers, MCP tools,
claims and audit — while the system of record for title/body/comments
can be external:

| Provider | System of record | Config |
|---|---|---|
| `:local` (default) | OpsCenter DB only | none needed |
| `:github` | GitHub Issues | `GITHUB_TOKEN`, `TICKET_GITHUB_REPOS` |
| `:jira` | Jira | `JIRA_BASE_URL`, `JIRA_EMAIL`, `JIRA_API_TOKEN`, `TICKET_JIRA_PROJECTS` |
| `:none` | nothing (sync disabled) | — |

## Resolution (per ticket)

1. `BacklogItem.ticket_provider` when pinned (stamped on first sync)
2. any linked project's `config["ticket_provider"]`
   (`"github" | "jira" | "local" | "none"`)
3. install default `TICKET_PROVIDER` env (default `local`)

Repo/project-key mapping is deployment config, set in your
ops-center-mgmt fork's env — never in core code:

```sh
TICKET_PROVIDER=jira
JIRA_BASE_URL=https://your-org.atlassian.net
JIRA_EMAIL=ops-bot@your-org.example
JIRA_API_TOKEN=…
TICKET_JIRA_PROJECTS='{"my-app":"ENG","other":"OPS"}'
TICKET_JIRA_DEFAULT_PROJECT=ENG
TICKET_JIRA_ISSUE_TYPE=Task   # optional; issue type for created issues (default Task)

# or GitHub:
TICKET_PROVIDER=github
GITHUB_TOKEN=…
TICKET_GITHUB_REPOS='{"my-app":"your-org/my-app"}'
```

## Sync semantics

- **Outbound is async.** Every backlog write enqueues
  `TicketSyncWorker`; narrative activities (comment/ship/supersede/…)
  enqueue a comment push. Failures stamp `sync_state: :failed` +
  `last_sync_error` and retry via Oban; `TicketPollWorker` (15 min)
  re-enqueues failures older than an hour.
- **Status mapping is one-way-ish by design.** Internal
  `:shipped`/`:superseded` closes/transitions the external issue.
  Inbound (webhook or poll fetch) refreshes title/body +
  `provider_status` only — internal status is **never** auto-flipped,
  because external "closed" can mean wontfix and shipping is an
  OpsCenter decision (`ship_backlog_item`).
- **Inbound never pushes back.** An inbound refresh (webhook or poll)
  strips OpsCenter's own `OpsCenter B-NNN` footer from the body and does
  not enqueue an outbound push, so a refresh can't echo or grow the
  footer (B-32).
- **A Jira copy of a comment names its writer** and, for a question (B-78),
  the person asked, by e-mail address (B-83): Jira itself shows the account of
  the API token as the author of every copy. GitHub copies carry no names,
  because the issue can be public. Replies written in the tracker do not come
  back.
- **Claims and assignment stay local.** Advisory leases and the assignee
  are OpsCenter-internal in every provider mode; mirroring the assignee to
  the tracker is a later ticket.

## Webhooks (inbound refresh)

Register outbound webhooks **from** your tracker **to** OpsCenter:

- GitHub: webhook on the mapped repos → `POST /api/webhooks/ticketing/github`
  with events Issues. Secret: `TICKET_WEBHOOK_SECRET` (HMAC-SHA256,
  `x-hub-signature-256`).
- Jira: webhook → `POST /api/webhooks/ticketing/jira?token=<token>`
  with `TICKET_WEBHOOK_TOKEN` (Jira webhooks carry no signature; the
  token in the URL is the credential — keep the URL secret).

Unmatched external keys are acknowledged and ignored: an issue created
directly in GitHub/Jira that OpsCenter never filed is not an error.

The 15-minute poll worker is the backstop for missed webhooks; it
refreshes items whose `provider_updated_at` is stale.

## MCP surface

Unchanged: agents keep speaking `B-NNN`. `get_backlog_item` rows now
also carry `ticket_provider`, `external_key`, `external_url`,
`provider_status` and `sync_state` when a provider is configured.

## Who can read a ticket

| Caller | Reads |
|---|---|
| Platform `admin`, platform `user` | Every ticket. |
| Key flagged `agent_principal` | Every ticket (the ops agent files and claims tickets with no mission). |
| `mission_user` | Tickets with no mission, tickets linked to a mission the caller is a member of (any membership role; one of several missions is enough), and tickets the caller requested or is assigned. Any other ticket is not readable. |

The rule is a read policy on the ticket, its activity trail, its claims and
its mission links (B-5423), so it holds for every tool: `list_backlog`,
`backlog_history`, `get_backlog_item`, `search_backlog`, `backlog_activity`,
`list_backlog_claims`, `list_forked_backlog`, `list_soaking` and
`list_graduation_ready`. Totals in the listing envelope count only what the
caller can read.

`claim_backlog_item`, `release_backlog_item` and `mark_backlog_implemented`
answer "no backlog item B-NNN" for a ticket the caller cannot read, the same
as for a number that does not exist. For everyone who can read the ticket a
claim is never refused, as before.

Reading is not writing. A mission user still cannot edit, comment on or ship
any ticket. `mark_backlog_implemented` changes the ticket's status, so for a
mission user it works only on a ticket of one of their missions, not on a
ticket with no mission; they can still claim that one.

Mission users read tickets with no mission by owner decision of 2026-12-27.
The first version of the read scope (v1.1.46) hid them.

## Assignment and inbox

A ticket carries three separate facts (B-5422):

| Fact | Meaning | Lifetime | Where |
|---|---|---|---|
| Requester | who asked | permanent | `requester_id`, stamped from the caller on create |
| Assignee | who is asked to do it | until changed or closed | `assignee_id`, optional `assignee_agent` |
| Claim | who is working on it now, on which host | lease, expires | `BacklogClaim` |

People and agents are both users. Many agents run on their owner's key, so
an assignment can also name the agent (`assignee_agent`, the same name
claims use): "assigned to U" is for any of U's sessions, "assigned to U /
ops_agent" is for that agent.

**Assignment never blocks.** Anyone allowed to work may still claim the
ticket. A claim by the assignee accepts a pending assignment (from the named
agent, when the assignment names one); the claim response then carries
`assignment_accepted: true`. Claims are otherwise unchanged and never
refused.

| Action | Who | What |
|---|---|---|
| `assign` | admin, the requester, the current assignee | `to` (an e-mail address or `me`), optional `to_agent`, optional `note`. State `pending`; assigning to yourself is `accepted`. |
| `unassign` | admin, the requester, the current assignee | Clears the assignment. Optional `note`. |
| `accept_assignment` | the assignee only | State `accepted`, clears `needs_triage`. Optional `impact` and `complexity` to triage in the same call. |
| `decline_assignment` | the assignee only | `reason` is required. State `declined`. |

An assignee must be an active user who can read the ticket (see "Who can
read a ticket"). An unknown address, an inactive user and a user who may not
read the ticket are refused with the same message, so assigning cannot be
used to find out who has an account.

The inbox is a query, not a table:

- **Inbox:** open tickets (not shipped, not superseded) assigned to the
  caller and not declined, newest assignment first. With an agent name it
  returns the tickets addressed to that agent plus those addressed to the
  user with no agent. Optional `state` (`pending`, `accepted`) and `project`.
- **Sent:** open tickets the caller requested, with assignee and state. A
  declined ticket leaves the assignee's inbox and stays here.

Every step writes an activity row (`assigned`, `unassigned`, `accepted`,
`declined`) with the actor and the other party's user id in `metadata`; the
note or the decline reason is the row's summary. Only user ids are stored on
the ticket and the trail, never an e-mail address.

`needs_triage` is a boolean beside the status: a ticket can wait for triage
in any open status.

A question asked on a comment (B-78, "waiting for me" on the Backlog page)
is a different thing from an assignment and is stored separately.

## A mission is required (B-5431)

A new ticket names at least one mission (`project_slugs`); several are
allowed. `create_backlog_item` and the form on the Backlog page refuse a
ticket with none, and the error names the field. The reason is the read
rule above: a ticket with no mission is readable by every signed-in user and
key, so the mission is what keeps a ticket to its members.

- A slug that names no mission is ignored beside one that does; if none of
  the slugs given exists, the ticket is refused.
- Tickets filed before this rule are untouched and stay editable. An update
  cannot take the last mission off a ticket that has one.
- The control plane's own filers (`file_agent_finding`,
  `propose_optimization_mission`, incident review follow-ups, the weekly
  scorer calibration) file under the platform's own mission, the `ops_center`
  system project, which platform admins and staff read. The two tools take
  an optional `project_slugs` to name other missions instead. On an install
  with no `ops_center` project these tickets are still filed, with no
  mission, and a warning is logged.
- The import action (`upsert`) is unchanged.

## Sending a ticket

A member of a mission can send a ticket to it (B-5423, action `submit`).

| Caller | May send to |
|---|---|
| Fleet operator (admin; a `user` when `USER_ROLE_SCOPE=fleet`) | any mission |
| Anyone else | a mission they are owner, admin or member of. A viewer cannot send. |

The caller gives a title, a body, one mission and optionally an assignee
(`to`, `to_agent`). The server sets the rest: the number, the requester,
status `open`, impact 3 and complexity 3, and `needs_triage`. Scores,
status, family, repo and number cannot be given.

Who the ticket goes to:

1. the assignee named in `to`, who must be assignable (see above), or the
   ticket is not filed;
2. else the mission's **ticket owner**, if one is set, still active and able
   to read the ticket;
3. else nobody: the ticket is unassigned and needs triage.

The ticket owner is `Project.ticket_owner_id`, a user id, set by a platform
admin to an active admin or platform user
(`OpsCenter.Planning.TicketOwner.set/3`). It is a column and not a `config`
key on purpose: config keys are exported to the mission's VM and change its
config hash.

Triage clears `needs_triage`: the assignee by accepting, or an admin with
`triage` (optional `impact`, `complexity`).

The requester may comment on their own ticket, and may withdraw it while it
still needs triage. A withdrawn ticket becomes `deferred` with a `withdrawn`
row on the trail; there is no separate status.

Sending is limited to 30 tickets per user per hour
(`config :ops_center, :ticket_submit_limit`).

## Inbox tools (MCP)

One module answers "what is waiting for this person":
`OpsCenter.Planning.Inbox` (B-5424). `waiting/2` returns two lists that stay
separate in the data model: the questions asked of the person on a comment
(B-78) and the tickets assigned to them. A ticket that is assigned to the
person and also carries a question for them is listed once, under assigned,
with `question_waiting`. `counts/1` gives `questions`, `pending` and `total`
for badges, `sent/1` the person's own requests. The `my_inbox` tool and the
web pages read this module, so their numbers agree.

| Tool | Who | Returns |
|---|---|---|
| `my_inbox` | any key | assigned tickets (the `list_backlog` envelope), plus `questions` and `counts`. Optional `agent`, `state`, `project`. |
| `my_sent` | any key | open tickets the caller requested, with assignee and state |
| `list_assignees` | any key that can see the mission | the mission's active members and the platform admins: label, role, recent agent names, `ticket_owner` |
| `send_ticket` | a member of the mission (not a viewer), a fleet operator | the new ticket's compact row |
| `assign_backlog_item` | admin, the requester, the current assignee | compact row |
| `unassign_backlog_item` | admin, the requester, the current assignee | compact row |
| `accept_assignment` | the assignee only | compact row |
| `decline_assignment` | the assignee only | compact row |
| `withdraw_ticket` | the requester, while the ticket needs triage | compact row |
| `list_unowned_backlog` | admin | open tickets that were declined, or are unassigned and need triage, oldest first |
| `triage_backlog_item` | admin | the ticket |
| `set_ticket_owner` | admin | `{project, ticket_owner}` |

Compact rows of every listing carry `requester`, `assignee` (e-mail labels,
resolved at read time), `assignee_agent`, `assignment_state` and
`needs_triage`. `list_backlog` and `search_backlog` take an `assignee` facet:
`me`, an e-mail address, or `none`.

Every tool reads the ticket as the caller first, so a ticket the caller may
not read answers "no backlog item" whether or not it exists. In
`OpsCenter.Agent.Policy` the six tools that send or answer are their own
class (`:inbox`): any key may call them and the ticket's policy decides.

An agent calls `my_inbox` with its agent name at session start, then
`claim_backlog_item` on what it takes; the claim accepts.

The web UI reads the same module: the Inbox page (`/inbox`), the "Waiting
for you" section of the Backlog page, the sidebar badge and Mission Control
(B-5425, see `docs/web-interface.md`).

## Adding a provider

Implement `OpsCenter.Ticketing.Provider` (create/update/comment/fetch/
parse_webhook), add one clause in `Ticketing.Sync.provider_module/1`,
wire credentials in `config/runtime.exs`, and add contract tests with
the `:ticketing_http_opts` Req.Test seam. No core changes.
