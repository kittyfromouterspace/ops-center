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
- **Comments are copied without their author**, and replies written in the
  tracker do not come back. Who a comment asks (B-78) stays local too.
- **Claims stay local.** Advisory leases are OpsCenter-internal;
  optionally mirror assignee later (not v1).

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
| `mission_user` | Tickets linked to a mission the caller is a member of, any membership role. A ticket with no mission is not readable. |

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

## Adding a provider

Implement `OpsCenter.Ticketing.Provider` (create/update/comment/fetch/
parse_webhook), add one clause in `Ticketing.Sync.provider_module/1`,
wire credentials in `config/runtime.exs`, and add contract tests with
the `:ticketing_http_opts` Req.Test seam. No core changes.
