# Web Interface

OpsCenter provides a real-time LiveView dashboard with a cyberdeck/CRT-themed UI built on DaisyUI.

The words the interface uses (one per concept) are listed in [glossary.md](glossary.md).

## Authentication

### Login Flow

1. Email + password at `/sign-in`
2. If user status is `:pending`, `:rejected` or `:deactivated` → denied with flash message
3. If TOTP 2FA is enabled → redirected to `/totp-verify`
4. TOTP code entry (6 digits) or backup code fallback. The code of the current and of the previous 30 second window is accepted; a backup code works once.
5. Rate limited: 5 attempts per 5 minutes per user
6. On success → redirect to original destination

### Pages before the app (B-5407)

Every page a person sees before the app is a controller page in one layout, `OpsCenterWeb.Layouts.auth/1`: the logo and the name above one card with one heading, one sentence saying what the page is for, the flash message and the form. The tab title is the heading.

| Page | Path | Posts to |
|------|------|----------|
| Sign in | `/sign-in` | `/auth/user/password/sign_in` |
| Sign in with a link | `/sign-in/link` | `/auth/user/magic_link/request` |
| Reset your password | `/reset` | `/auth/user/password/reset_request` |
| Choose your password (reset and invitation) | `/password-reset/<token>` | `/auth/user/password/reset` |
| Confirm your email | `/confirm_new_user/<token>` | `/auth/user/confirm_new_user` |
| Sign in (from a sign-in link) | `/magic_link/<token>` | `/auth/user/magic_link` |
| Two-factor authentication | `/totp-verify` | `/totp-verify` |
| Sign out | `/sign-out` | `DELETE /sign-out` |

The forms are native and post to AshAuthentication's routes, which do the authentication, the tokens and the mails; `AuthController` receives the outcome. The fields carry `autocomplete` values (`username`, `current-password`, `new-password`, `one-time-code`), and nothing waits for JavaScript. AshAuthentication's own LiveView pages are not mounted.

A page that a mailed link leads to checks the link first (`AuthPageController.link_valid?/2`). A used or expired link shows "This link no longer works" with a way to ask for a new one.

`GET /sign-out` never ends a session: it shows one button. The sidebar's "Sign out" and that button send `DELETE /sign-out`, which leads to `/sign-in`.

The sign-in mails (password reset, sign-in link, confirmation, invitation) share one template in `OpsCenter.Accounts.User.Senders.AuthEmail`, sent through every mail provider.

`/totp-verify` is a controller page with plain POST forms, not a LiveView (B-5392). It works without JavaScript, so a password manager can fill and submit it as soon as the page loads, and the code is never part of a URL. `TotpController` is the only code that writes `totp_verified` and `totp_verified_at` to the session.

### Deactivating a user (B-5399)

An admin deactivates an active user on the Users page (`User.deactivate`). Nothing is deleted, and "Reactivate" makes the account active again. Deactivation, like rejection, ends what the account can do:

- API keys are revoked and stay revoked after a reactivation; API sockets close.
- Every stored token is revoked: browser sessions, and reset, invitation and sign-in links still in a mailbox. OAuth refresh tokens are revoked.
- Pages the user has open go to the sign-in page at once.
- Sign-in by password, magic link and password reset is refused, and no reset or sign-in mail is sent to the address.

An admin cannot deactivate their own account. The last active admin cannot be deactivated and cannot lose the Admin role. The code is `OpsCenter.Accounts.AccessRevocation`; the status is also checked wherever a credential is used (`LiveUserAuth`, `RequireApiAuth`, `AuthController`).

### Confirmations and error messages (B-5399)

A destructive or disruptive action asks first, and the question names what it acts on (`data-confirm` on the control, so the browser asks before the event is sent and before any step-up prompt). Pages offer only the actions that fit the current status (a stopped VM offers Start, not Stop). Errors are shown as sentences through `OpsCenterWeb.ErrorMessage`; a page never shows an inspected term. Detail that has no readable form goes to the server log.

### Step-up confirmation (B-5106)

Sensitive actions need a TOTP code confirmed within the last 10 minutes (`:step_up_window_s`, default 600):
- **Secrets:** saving, toggling and deleting secrets and bindings, and resolving secrets.
- **Users:** creating, approving, rejecting and deactivating users, and changing roles (a role changes on Save).
- **Settings:** revoking fleet keys, disconnecting GitHub, and adding, toggling and deleting add-ons.
- **Security:** creating a personal API key.
- **Missions:** adding a mission (B-5395): the repository named there decides which code runs on the servers.

If the last confirmation is older than that, the action does not run yet. The page shows a prompt for a code (authenticator or backup code). A correct code runs the action with what the user had entered; nothing is typed again and the page does not reload (B-5393). Cancel drops the action. The confirmation then holds for that page for the same 10 minutes; another page asks again once the confirmation from sign-in is too old. Users without TOTP cannot run these actions until they set it up under Security. The list of guarded actions is in `OpsCenterWeb.StepUp`.

Codes are checked in one place, `OpsCenter.Accounts.SecondFactor`: 5 attempts per 5 minutes per user, counted together for sign-in and for the prompt.

Sign-in counts as a confirmation. Step-up guards against code acting as the user without asking them, for example a script on a mounted add-on page (see [addon-mounts-security.md](addon-mounts-security.md)).

### Authorization

- **Roles**: `:admin` and `:user` (platform_role on User)
- **User status**: `:pending`, `:active`, `:suspended`
- New signups get `status: :pending` — admins must approve
- All Ash resource write actions require `:admin` role
- Admin-only pages (Users, Secrets) redirect with error flash

### Security

| Feature | Implementation |
|---------|---------------|
| Session timeout | 1 hour inactivity (SessionTimeout plug) |
| Rate limiting | 10 req/60s on auth, 60 req/60s on API (Hammer) |
| CSRF | Phoenix built-in |
| CSP | SecurityHeaders plug |
| HSTS | SecurityHeaders plug |
| Webhook verification | HMAC-SHA256 (per-project or global secret) |
| Internal API auth | Bearer token (VerifyInternalToken plug) |
| Secret encryption | Cloak AES-256-GCM at rest |
| Audit logging | AuthEvent records for all auth attempts |

## Tenant access (B-4846)

`OpsCenter.Access` decides who sees which tenant's data:

| Who | Sees |
|-----|------|
| Platform `admin` | Everything, including `release_cookie`. |
| Platform `user` | Only the projects it is a member of, unless the install sets `USER_ROLE_SCOPE=fleet`. With that set, every `user` is a fleet operator, which fits a single-team install. |
| `mission_user` | Only the projects it is a member of. |

- **Host-level data** is for fleet operators only. That covers `get_logs` with `server`/`unit`, `list_log_sources`, `haproxy_backends`, `running_vms` and `cluster_status`.
- **Project-bound records** (replicas, builds, artifacts, deployments, alerts, incidents, health checks, metrics, servers and similar) follow the same rule. A non-operator reads only the rows linked to its projects. It sees only its own user record and its own memberships.
- **Fleet summaries:** `list_vms`, `deployment_status` and `active_builds` return only the caller's projects. `step_timing_stats` and `change_failure_rate` need a `project` the caller can access. The cross-project form is for fleet operators.
- **Still shared with every `user`:** the planning backlog and documents, insight situations, campaigns and cost allocation. Keep that in mind before inviting users from another organisation.
- **Planning backlog for a `mission_user` (B-5423):** tickets with no mission, tickets linked to a mission it is a member of, and tickets it requested or is assigned, with their activity trail and claims. Any other ticket is not readable. Keys flagged `agent_principal` read the whole backlog, like a `user`. See [ticketing.md](ticketing.md#who-can-read-a-ticket).
- **App logs** (`get_logs` with `project`, `get_vm_logs`) are readable by members of that project. A tenant's LogsQL `filter` may not contain parentheses or pipes, so it cannot widen the query.
- **Agent memory:** a project's memory belongs to its members. Every key can read the `ops`/`shared` pools, but only fleet operators can read `group:*`. The pools are written only by admins and keys flagged `agent_principal`.
- **Project fields:**
  - `release_cookie` is visible to admins only.
  - `config` is visible to admins, fleet operators and the project's owner/admin members.
  - Only admins may change the fields that place a project on the fleet: slug, network, target servers, artifact source, cookie, config, composition, mission group and similar. Owners change config keys via `set_config_key`.

**GDPR:** app logs can contain personal data. Grant project membership only to people who need it, and keep `USER_ROLE_SCOPE=fleet` off when users from different organisations share an install.

## Pages

### Command Center

**Dashboard** (`/`) — Real-time overview with:
- Server status cards with CPU/memory/disk gauges
- Active deployment count and status
- Critical health check summary
- Overall system status indicator
- Auto-refreshes every 5 seconds via PubSub

**Pending updates (B-5112).** A project with an update on its way shows an
`UPDATING` pill instead of green, with the reason as its title, on the
sidebar, the Missions page and the project page ("Pending update" in the
Desired State card). The reasons come from `OpsCenter.PendingUpdates`:

- an open release (awaiting approval, waiting for an earlier platform step,
  starting or rolling out);
- a newer GitHub head than the deployed source, unless the intent is
  version-pinned;
- a reconciler hold that lifts by itself (`:await_swap_ratelimit`,
  `:await_deploy_settle`, `:await_build_quiesce`, `:await_peer_serving`), with
  its end time where the reconciler's rule gives one.

Drift with such a reason reads `UPDATING`; drift without one stays `DRIFT`,
and down, paused and degraded are never hidden. While a release is open,
Mission Control shows a release line under the status strip with each
platform step: done (✓), rolling out (with its hold), or waiting.

### First run (B-5395)

A new installation has no server and no mission. For an admin, **Missions** (`/missions`) then shows a checklist ("Getting started"): turn on two-step sign-in, add a server, connect GitHub, add a mission. Each open step links to where it is done; a step is ticked from what exists (`OpsCenterWeb.FirstRun.steps/1`). The checklist goes away once there is a server and a mission.

**Add a mission** (`/missions?new=1`, admins) takes a name, a slug, the repository, the stack, the branch, an optional public domain and the servers to run on. It runs the same action as the MCP tool `add_project`, then opens the mission's page, where the Settings tab offers Provision. It needs a step-up confirmation.

Empty lists say what is missing and what to do next, with a link where there is a place to go (the `:action` slot of `<.empty_state>`).

**Cost** opens on the current month until a month has been stored, then on the previous month.

### Hardware Ops

**Servers** (`/servers`) — Grid of server cards showing status, IP, specs, metric gauges.

**Server Detail** (`/servers/:id`) — Tabs:
- Overview: Metric gauges, VMs running on this host
- Telemetry: Historical metric charts
- Actions: Drain/bring-online

**VMs** (`/vms`) — Fleet view of all Firecracker containers with status, service name, node, port.

**VM Detail** (`/vms/:id`) — Tabs:
- Overview: Health checks, Consul metadata
- Metrics: Current resource usage
- Actions: Start/stop/restart

**Databases** (`/databases`) — Grid of the databases OpsCenter manages: each mission's database, OpsCenter's own, and the MySQL, MariaDB and Redis ones of configured hosts. Other PostgreSQL databases on the same cluster are behind "Show other databases" (B-5395); the monitor still records them and Drift still reports them.

**Database Detail** (`/databases/:id`) — Tabs:
- Overview: Size, connections, status
- Backup/restore controls
- Replication status

### Deployables

**Projects** (`/projects`) — Mission list with create form. Filter by status. Each card shows project name, domain, status, VM count.

**Project Detail** (`/projects/:id`) — Complex page with:
- Deploy trigger (branch selection, manual deploy button)
- Configuration editing (memory, CPU, port, domain, target servers)
- Environment variables (container binding management)
- Deployment history
- Team members (role management)
- Provisioning status and controls
- Env file regeneration button
- **CRONS** tab (B-21): the project's crons with schedule, next run and last run; admins can run now, pause and resume (see [crons.md](crons.md))

**Deployments** (`/deployments`) — History of all deployments, filterable by project. Progress bars show pipeline stages.

**Deployment Detail** (`/deployments/:id`) — Live log viewer with status badges and deployment timeline. Logs stream in real-time via PubSub.

**Build Container** (`/build-container`) — Build VM status:
- Infrastructure health checks (build agent, host daemon connectivity)
- Active builds list
- Build history

### Sys Ops

**Command Center** (`/dashboard`) — the alert board (the old `/monitoring` page is no longer routed):
- Active alerts with severity, category and owning-project badges
- Filters (in the URL, so a filtered board can be linked): `?project=<slug>` (alerts the project owns or is affected by) and `?category=<category>`
- Health check status for all services
- Recent alert history

**Notifications** (`/notifications`, every signed-in user) — your own push preferences: a default row plus optional per-project overrides (tier page/notify/off, categories, host alerts on/off). Same store as `/api/v1/notification-preferences`.

Alert visibility (B-2316): `admin` and `user` see every alert; a `mission_user` sees the alerts of projects it belongs to — owned ones, plus unowned host alerts on a host the project runs on. Platform alerts (no affected project) are full-access only. Mission control (`/`) applies the same rule.

**Logs** (`/logs`) — VictoriaLogs integration:
- Full-text search with filters (time range, service, level)
- Live tail mode (5-second polling)
- Log histogram visualization

**Backups** (`/backups`) — Database backup management:
- Trigger manual backups
- View backup history with Tarsnap archive info
- Backup stats

**Secrets** (`/secrets`) — Admin-only:
- Secrets tab: CRUD for encrypted key-value pairs (organized by service)
- Bindings tab: Map secrets to project env vars
- Changes trigger automatic env file regeneration

**Approvals** (`/approvals`) — Admin-only (B-5057). The sidebar entry shows how many proposals are waiting.
- Agent action proposals: approve, reject or approve & dispatch. A reason is always required.
- Approved proposals that have not run yet: dispatch.
- Proposals whose triggering alert has since resolved are marked moot and can be rejected in one click.
- With a coding-agent service configured (`CODING_AGENT_URL`, the Agents add-on), its gate cards (approve/deny) and held pull requests (merge) also appear. These decisions use core's `CODING_AGENT_TOKEN` and name the signed-in human. If the service is unreachable, a banner says so and proposals still work.
- The page refreshes on every approvals event and polls the service every 15 s.

**Users** (`/users`) — Admin-only:
- Pending user approvals
- Active user list with role management
- Invite new users. The invitation is an email with a link on which the operator chooses a password (B-5405). The link is a password reset token: it works once, expires with the reset token lifetime (3 days) and confirms the address. No password is generated for the account, so nothing can sign in before the operator has chosen one. If the mail cannot be delivered, no account is created. After choosing a password the operator lands on Security to set up two-factor authentication.
- Resend the invitation while the operator has not chosen a password

**System settings** (`/settings`) — Admin-only, in three tabs (B-5401). The tab is part of the address (`/settings?tab=access`):
- **Integrations** (the landing tab):
  - GitHub: an OAuth connection or the GitHub App (create it from a manifest, check its installation, remove it; see [github-app.md](github-app.md)), and whether GitHub still accepts the credential
  - Webhooks: whether the default Discord or Slack webhook is set, and its kind. The address is never shown. Personal notification preferences are on `/notifications`
  - Add-ons: register, enable/disable, check and remove add-ons, and see their health (see [addons.md](addons.md))
- **Access**: every API key on the installation, with revoke. A user's own keys are created on Account (`/security?tab=api_keys`)
- **About**: the running release, commit and build hash, and the MCP endpoint

**Security** (`/security`) — Per-user account security:
- Password change
- TOTP 2FA setup/disable (QR code generation)
- Backup code display/regeneration
- API keys: revoked keys are hidden behind a "show revoked" toggle
- A secret shown only once (a new API key, the backup codes) appears in a
  card with copy and download buttons. It is dismissed by ticking "I have
  stored it"; leaving the page while it is on screen asks first
- Auth event audit log

## API Endpoints

### Public API (`/api/*`)

| Method | Path | Purpose | Auth |
|--------|------|---------|------|
| POST | `/api/servers/:id/drain` | Drain server | Bearer token (admin) |
| POST | `/api/servers/:id/bring-online` | Bring server online | Bearer token (admin) |

### Webhooks (`/api/webhooks/*`)

| Method | Path | Purpose | Auth |
|--------|------|---------|------|
| POST | `/api/webhooks/github` | GitHub push and GitHub App installation events | HMAC-SHA256 signature (global, GitHub App or per-project secret) |
| POST | `/api/webhooks/deploy` | Generic deploy trigger | Bearer token (admin) |

### Internal API (`/api/internal/*`)

| Method | Path | Purpose | Auth |
|--------|------|---------|------|
| POST | `/api/internal/append_log` | Build Agent log streaming | Internal token |
| POST | `/api/internal/update_status` | Build Agent status updates | Internal token |

### Health Check

| Method | Path | Purpose | Auth |
|--------|------|---------|------|
| GET | `/health` | Liveness probe | None |

## Credentials and logs (B-4848)

- Request and socket-connect params whose names contain `password`,
  `token`, `secret`, `api_key`, `apikey`, `code`, `cookie` or
  `authorization` are logged as `[FILTERED]` (`config :phoenix,
  :filter_parameters`).
- `/api/webhooks/ticketing/jira` reads its shared secret from the
  `x-opscenter-ticketing-token` header first. Jira Cloud cannot send custom
  headers, so `?token=` is still accepted. A reverse proxy's access log may
  record that query string, so turn query logging off there or rotate the
  token if it leaks.
- Guest VM serial output (the app's stdout/stderr) is shipped to the log
  store as-is by the host log forwarder. An app that prints secrets puts
  them in the logs.

## Components

### ops_components

Custom infrastructure UI components:
- `status_badge` — Color-coded status atoms (green/warning/error/info)
- `metric_gauge` — Radial progress meter (green <70%, yellow 70-90%, red ≥90%)
- `server_card` — Card with name, role, gauges, IP
- `vm_row` — Table row with VM details and action buttons
- `deployment_progress` — Pipeline stage progress bar
- `page_header` — Title + subtitle + action buttons
- `dossier_card` — Standard card with fields and status
- `tab_nav` — Tab navigation with active state
- `log_viewer` — Code block for log output
- `empty_state` — Icon + message when no data

## Questions on tickets (B-78)

Admins can comment on a ticket page (`/backlog/B-NNN`) and choose one other active admin to ask for an answer.

- The question is listed under **Waiting for you** on the Inbox page and at the top of the Backlog page of the person asked, and counted in **Needs you** on Mission Control.
- It stays there until that person writes a comment on the ticket page. One comment answers all their open questions on that ticket.
- A comment over MCP does not count as the answer: an agent uses its owner's key, so its comments carry the owner's name.
- No email is sent.

**Privacy:** comments are readable by everyone who can see tickets, agents included, are kept with the ticket, and are copied to the connected ticket tracker. A Jira copy also carries the e-mail addresses of the writer and the person asked. Text that looks like a secret is refused, but the check only knows common patterns.

## Inbox (B-5425)

`/inbox` is open to every role and sits in the sidebar directly under Approvals. Its badge is the number of open questions plus pending assignments.

- **Waiting for you** has two lists. *Questions* are the questions asked of you on a ticket (above). *Assigned to you* are the open tickets assigned to you: number, title, mission, who sent it and when, with **Accept**, **Decline** (asks for a reason) and **Hand on** (pick a person). An accepted ticket stays listed until it closes but no longer counts. A ticket that is assigned to you and also carries a question for you is listed once, under Assigned, marked "Question waiting".
- **Sent by me** lists your open tickets with the assignee and the state. A declined ticket shows here.
- **Send a ticket** takes a mission, a title, a description and optionally a person. You can choose the missions you are owner, admin or member of (a fleet operator: every mission). Without a person the ticket goes to the mission's ticket owner, or waits for an admin. `/inbox?new=1&mission=<slug>` opens the form with the mission chosen.

The same section is at the top of the Backlog page, with at most five rows of each kind and a link to the Inbox when there are more. Mission Control's **Needs you** counts "Questions for you" and "Tickets assigned to you" (pending only); both link to the Inbox. All of them read `OpsCenter.Planning.Inbox`, so the numbers agree.

Who can be picked as assignee: the active members of the ticket's missions and the platform admins. For a ticket with no mission a fleet operator picks from all active users, anyone else from the admins. The server checks the person again.

The ticket page (`/backlog/B-NNN`) opens for anyone who may read the ticket; a ticket you may not read shows "not found". It shows who requested the ticket, who it is assigned to (and the agent, if one is named) and the state. An admin, the requester and the assignee can change or clear the assignee. The requester can comment; asking a named person stays for admins. The Backlog list has an Assignee column and an "Assigned to" filter (anyone, me, nobody, a person) and stays for fleet operators.

The mission's ticket owner is set with the `set_ticket_owner` MCP tool; there is no field for it in the mission settings yet.
