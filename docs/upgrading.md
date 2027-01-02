# Upgrading

## v1.1.0: new migration baseline

v1.1.0 replaces every earlier database migration with one baseline migration
(`priv/repo/migrations/20261218000000_baseline_v1_1.exs`). The baseline:

- creates the whole schema on an empty database;
- does nothing on a database that already ran every pre-v1.1.0 migration
  (it finds the last of them, `20261217200453`, in `schema_migrations`);
- refuses to run on a database with an older OpsCenter schema, with an error
  that points here.

A pre-v1.1.0 installation cannot be upgraded in place. Either:

1. Bring the database to the final pre-v1.1.0 schema, compare it with a fresh
   v1.1.0 schema (`pg_dump --schema-only` of both, then `diff`), and when they
   match, record the baseline as applied:
   `INSERT INTO schema_migrations (version, inserted_at) VALUES (20261218000000, now());`
2. Or install v1.1.0 on a fresh database and move your data across
   (`pg_dump --data-only` from the old database, restore into the new one).

Back up the database before either path.

## v1.1.1

No database migrations. The Elixir libraries stay at v1.1.0.

- Release tags are signed from this version on: see `release-signing.md`.
- Run the `falco` role before upgrading ops-center-host. The drift scan now
  really compares `nftables.conf` and `sshd_config`, so outdated reference
  copies are reported as `host_config_drift`. The role also removes a
  world-readable copy of `wg0.conf`. If other people or services have accounts
  on your hosts, rotate the WireGuard keys.
- Outgoing mail can read its key and sender from the secret store.

## v1.1.10

- Migration `b4874_release_channel`: two new tables (`release_channels`,
  `release_candidates`) and nullable columns (`build_queue.verify_tag`,
  `build_artifacts.release_tag`, `release_tag_signer`). Additive.
- Release channel (B-4874): the installation can follow signed release tags by
  itself. Off by default. See `infrastructure/runbooks/release-channel.md`.
  It needs a builder from v1.1.10 or later: an older builder ignores
  `verify_tag`, and the channel refuses its builds as unverified.

## Next release

**Patched OTP releases (B-91).** Core and the builder are now built with OTP
29.2, the host agent with OTP 28.5.0.11, and the build default moves from
28.5.0.8 to 28.5.0.11. This closes the OTP advisories published up to
2026-12-31, among them a TLS 1.2 client flaw that affected the host agent's
calls to the control plane. No database migration and no configuration
change.

- The first build of each platform project after the upgrade installs the new
  OTP on the build VM. Where no precompiled build exists this is a compile of
  about ten minutes, once per OTP release.
- Run `playbooks/update-build-agent-env.yml` after the upgrade so an existing
  build VM's default follows. A project with its own `.tool-versions` is built
  with that version either way; move your own projects to a patched release
  too.
- The vendor check reads the declared build default, not what a release was
  built with. Its erlang advisory alert clears with this upgrade whether or
  not the playbook has run.
- `playbooks/bootstrap-builder.yml` now pulls the toolchain image for OTP
  29.2 on the same Alpine release as before.

## v1.1.48

Upgrade core, ops-center-host and ops-center-builder together (the release
channel does this). Host and builder change only their version. No database
migration.

**Check before upgrading: declare Mailpit where it runs (B-95).** An install
that runs the `mailpit` role adds `"mailpit"` to that server's `capabilities`
in the fleet declaration (`FLEET_SEED_JSON`) before the rollout, so the
rollout's seed declares `mailpit.service` there. Without it the
`undeclared_unit` alert for that unit stays.

**Run after upgrading: the `fusebox` tag on every compute host (B-96).** The
role now writes `FUSEBOX_EXPECTED_LISTENER_PORTS` from the host services the
inventory enables on that host (SQL, Redis, Sentinel, the primary-check
helper, Mailpit), plus `fusebox_expected_listener_ports_extra`. Until the run,
`host_new_listener` keeps firing for those ports. The run restarts the host
agent. `host_expected_listening_ports` in the `falco` role never fed this
scan; the hint and the runbook now name the variable that does.

- **Log findings resolve when a service goes quiet (B-84).** A complete,
  untruncated scan of a rule now covers every scope of that rule, so a
  finding whose lines stopped altogether resolves, and so does its alert.
  Expect old log findings and their alerts to clear on the first scan after
  the upgrade. A peer that times out is now reported as an error by the
  cluster log query instead of being dropped.
- **The health row no longer shows a healthy app as critical (B-86).** When
  the direct request to a replica gets no answer and the host's own probe of
  the same replica has a current `ok`, the row passes and names the path.
- **New rule `AppNotServing` (B-87).** A warning (notify, 180 s grace) when an
  HTTP-serving replica's VM is up, the host probe says the app does not
  answer, and its heartbeat is fresh or was never sent. Quiet for paused,
  deploying and worker placements. It is live, not shadow.
- **Units of shipped roles are declared (B-95).** `mariadb.service` and
  `redis.service` on the servers in the control plane's SQL and Redis host
  config, `redis-sentinel.service` and `mailpit.service` by capability,
  `systemd-timesyncd.service` and `epmd.service` on any host.
- **Certificate status rows follow the served domains (B-100).** A domain
  that left every project loses its status row at the next check, and the
  rule skips `.internal` and `.lan` names, like certificate issuing does.
- **Vendor advisory findings carry the advisory's rating (B-101).** Critical
  gives critical, low gives info, anything else warning; an artifact outside
  the execution path stays info. Routing stays notify. Expect open
  `vendor_artifact_stale` advisory alerts to change severity.

**MySQL backups on an async replica (B-85).**

- **Only hosts with the MySQL backup pass on (`db_backup_mysql_enabled`).**
  Run `deploy-backups.yml` for them to get the new script.
  - Outside a group, the pass now reads the replication state. A replica
    whose replication stopped, or that is more than
    `db_backup_mysql_max_replica_lag` seconds behind (default 300), is not
    dumped and the run fails (`mysql:*`). Before, it was dumped as if
    current. A primary, a standalone server and a group member behave as
    before.
  - A failed database listing now fails the run instead of dumping nothing
    and reporting success.
- **An install on the async primary/replica pair** (no MySQL group) gets
  nightly MySQL dumps by setting `db_backup_mysql_enabled: true` for its
  replica host. See `infrastructure/runbooks/database-backups.md`, "MySQL and
  MariaDB", for which host, the off-site limits and how to restore.
- `deploy-backups.yml --check --diff` no longer prints the internal API
  token: the env file task shows no diff.
- `backup_stale` names the engine of a MySQL/MariaDB database
  (`shop (mysql)`) and carries `engine` in its metadata. It no longer fires
  for Redis rows, which nothing dumps. No migration.

**Names in Jira copies (B-83).**

- A comment copied to Jira now starts with the e-mail address of its writer
  and, for a question, of the person asked. Everyone who can read the Jira
  project sees them. GitHub copies carry no names. No migration, nothing to
  set.

## v1.1.47

Upgrade core, ops-center-host and ops-center-builder together (the release
channel does this). Host changes only its version.

**Check before upgrading: new tickets need a mission (B-5431).** From this
release, `create_backlog_item` (and the New ticket form) refuses a ticket
that names no mission: "a ticket needs a mission: name at least one mission
(several are allowed)". Every agent, script or integration that files
tickets over MCP must pass `project_slugs`. Existing tickets without a
mission are unchanged and stay editable, but an update cannot remove a
ticket's last mission.

**Two database migrations.** Back up the database first.

`20261227152414_b5422_ticket_assignment` adds seven nullable or defaulted columns to
`backlog_items` (`requester_id`, `assignee_id`, `assignee_agent`,
`assignment_state`, `assigned_at`, `assigned_by_id`, `needs_triage` default
false) and two partial indexes. It then fills `requester_id` for existing
tickets from the oldest `filed` activity that has an actor; tickets filed by
the system or imported stay empty. The update touches each ticket once, so
on a large backlog it takes longer than a schema-only change. Rolling back
removes the columns and the indexes.

`20261227154311_b5423_ticket_owner` adds one nullable column,
`projects.ticket_owner_id`. Schema only.

- **Requester and assignee on tickets (B-5422).** A ticket records who asked
  for it and, separately from a claim, who is asked to do it. New ticket
  actions: assign (to an e-mail address or yourself, optionally naming an
  agent), unassign, accept and decline (a reason is required). Admins, the
  requester and the current assignee may assign; only the assignee accepts
  or declines. Claiming a ticket assigned to you accepts the assignment, and
  the claim response then says `assignment_accepted: true`. Claims are never
  refused because of an assignment. No foreign keys to users: a deleted user
  leaves an id that reads as nobody. See `docs/ticketing.md`, "Assignment
  and inbox". The assignee may also mark the ticket implemented.
- **Controls that did nothing now work or are gone (B-5396).** Dispatching
  from `/drift` works again: the dialog crashed, and the action refused
  every dispatch from that page before it ran. Also: the incident draft is a
  form with "Done editing" (Publish still runs the secret check), the server
  page marks a draining server, Secrets "Test resolve" shows its result,
  Reject on Approvals asks for the missing reason, a flash goes away with
  the next action, and Host security filters apply at once. Status texts
  that no data stood behind ("Systems Nominal" and the like), the empty
  Maintenance tab and the static Host security cards are removed. Mission
  settings say when no target servers are configured. A blank install
  creates its Demo mission again.
- **Mission settings and bindings refuse impossible values (B-5396).**
  Memory, disk and CPU must be 1 or more, the port between 1 and 65535, and
  the health path must start with `/`. An environment variable name for a
  binding may hold only letters, digits, underscores and hyphens and must
  not start with a digit. Both are checked only when the field changes: a
  mission or binding that already holds such a value keeps working and can
  be edited to fix it. API and MCP clients that send such values get a
  refusal with the reason. A new ticket's number, when given, must look like
  `B-<digits>`; left out, one is allocated. `set_cron` refusals are now one
  plain line.
- **Static sites need only their pages (B-5432, builder).** A `static`
  project without its own executable `bin/<slug>` now gets a platform start
  script: nginx on `$PORT` with `/health`, no folder listings, `bin/` and dot
  files hidden, and the in-VM heartbeat, so the site converges. The guest
  packages are `nginx curl` instead of `python3`. **Check before
  upgrading:** a static project that relied on having no start script of its
  own switches from Python's server to nginx on its next build. A
  repository's own `bin/<slug>` is kept as it is.
- **Inbox (B-5423, B-5424, B-5425).** A new Inbox page (`/inbox`, under
  Approvals in the sidebar, with a badge) for every signed-in role: questions
  asked of you, tickets assigned to you (accept, decline with a reason, or
  hand on), and the tickets you sent. The Backlog's "Waiting for you" section
  and Mission Control's Needs you show the same two kinds and the same
  counts. The ticket page now opens for anyone who may read the ticket
  (others get "not found") and shows the requester and assignee; the Backlog
  list gains an assignee column and an "Assigned to" filter.
- **Sending a ticket (B-5423).** Members of a mission (owner, admin or
  member, not viewer), and fleet operators for any mission, can send a
  ticket to it from the Inbox or with `send_ticket`. The server sets the
  number, impact and complexity 3 and "needs triage". It goes to the named
  person, else to the mission's ticket owner, else it stays unassigned for an
  admin to triage. An admin sets the ticket owner with `set_ticket_owner`
  (there is no field in mission settings yet).
- **New MCP tools:** `my_inbox`, `my_sent`, `send_ticket`,
  `assign_backlog_item`, `unassign_backlog_item`, `accept_assignment`,
  `decline_assignment`, `withdraw_ticket` and `list_assignees`; for admins
  `list_unowned_backlog`, `triage_backlog_item` and `set_ticket_owner`.
  Backlog listings gain `requester` and `assignee`; project tools return
  `ticket_owner_id`.
- **Tickets the platform files itself (B-5431).** Agent findings,
  optimisation missions, incident follow-ups and scorer calibration tickets
  are filed under the platform mission (the `ops_center` system project). On
  an install without that project they are still filed without a mission,
  and a warning is logged. `file_agent_finding` and
  `propose_optimization_mission` accept `project_slugs`.
- **Mission users read tickets with no mission (B-5423).** This widens the
  v1.1.46 rule: a mission user now reads a ticket that is linked to none of
  the missions, as well as tickets of their own missions; tickets linked
  only to other missions stay hidden. They can claim and release a ticket
  with no mission, but not mark it implemented, edit, comment on or ship
  it. Owner decision 2026-12-27.
- **Drift shows only version drift (B-5404, step 2).** Eight columns, with
  build, resources, reconciler decision and placement in a row detail, and
  `?filter=drift` (default), `paused` or `all`. Fusebox peers, the search
  index, Meilisearch base snapshots and the cron checks moved to the new
  Platform health page (`/platform`, Infrastructure section); the Databases
  panel is gone. Audit now lists operator actions (Drift dispatches, cron
  and process overrides, renames) with who, why and the result, and
  `?filter=failed` shows only failures. Incidents opens filtered with
  `?filter=unreviewed`. The Alerts and Agent findings links from Needs you
  still open their page unfiltered.
- **Plain messages (B-5402).** The remaining all-caps messages are
  sentences, and Deployments and Logs say "your missions" to users who see
  only their own.
- The Ansible role tests get 180 seconds (B-5410); test suites only.

## v1.1.46

Upgrade core, ops-center-host and ops-center-builder together (the release
channel does this). No database migrations. Host and builder change only
their version.

- **Questions on tickets (B-78).** An admin can write a comment on the ticket
  page and ask another admin for an answer. The question shows under "Waiting
  for you" on their Backlog page and in Needs you on Mission Control until
  they reply on the ticket page. Nothing to set. API: `needs_you` gains
  `questions`.
- **Mission users read only their own missions' tickets (B-5423).** Until now
  a mission user could read the whole backlog over MCP, with its activity and
  claims. They now read only tickets linked to a mission they are a member
  of, and a ticket with no mission is not readable by them. Staff, and keys
  flagged `agent_principal`, still read everything.

## v1.1.45

Upgrade core, ops-center-host and ops-center-builder together (the release
channel does this). No database migrations. Host and builder change only
their version and test fixtures.

- **The VMs tab lists the running VMs again (B-73).** Servers > VMs, the VMs
  tab of a server and the ops agent's context read a table that nothing has
  written since Consul was retired, so they always said there are no VMs.
  They now show the VMs from the heartbeats, like the MCP tool `list_vms`. A
  card opens the VM's mission, and a failed read says so. Only admins see the
  VMs of system missions.
- **Shorter Mission Control (B-5404, step 1).** The start page keeps the
  status strip, the counts that need a person, the top situations, the fleet
  and a running release. Traffic, automation and recent changes moved to the
  new Activity page (`/activity`), and all open situations, with their
  labelling form, to Alerts > Situations. Some "Needs you" links open their
  page without the matching filter until step 2.

## v1.1.44

Upgrade core, ops-center-host and ops-center-builder together (the release
channel does this). No database migrations. Host and builder change only
their version.

- **Pages moved; old addresses redirect (B-5397).** The Dashboard, Atlas,
  VMs, Build and Backups pages are gone; their content is now in tabs on
  Servers, Deployments, Databases and Logs, and the old dashboard is the new
  Alerts page. These addresses answer with a permanent redirect (301) that
  keeps the query string:

  | Old | New |
  |---|---|
  | `/dashboard` | `/alerts` |
  | `/atlas` | `/servers?tab=services` |
  | `/vms` | `/servers?tab=vms` |
  | `/build` | `/deployments?tab=builds` |
  | `/backups` | `/databases?tab=backups` |
  | `/log-analysis` | `/logs?tab=findings` |
  | `/dispatch-audit` | `/audit` |

  `/log-analysis?id=X` redirects to `/log-analysis/X`. The sidebar is
  regrouped: Approvals at the top, then Delivery, Infrastructure, Admin and
  Personal. Update bookmarks, runbook links and monitoring checks that point
  at the old addresses.
- **Role-aware pages (B-5398). Check before upgrading:** operators whose API
  keys relied on seeing every campaign, or non-admins who used Secrets or
  System settings, will lose that access.
  - The sidebar and the pages now follow one rule per role. Secrets, Users
    and System settings are for admins only; servers, databases, Drift,
    Cost, Audit, Backlog and Approvals need a fleet role. Anyone else who
    opens such an address is sent to Missions with "You do not have access
    to that page."
  - Actions a role cannot run (run backup, drain a server, start or stop a
    VM, publish an incident, verdicts) are hidden instead of failing on
    click.
  - A user with the platform role User who is a member of missions keeps
    Deployments and Logs, limited to those missions; Alerts needs a fleet
    role.
  - A user with the role Mission user sees only Missions (their own),
    Notifications and Account. Deployments, Logs, Alerts and Backlog are
    refused for them, also when opened by address.
  - Log search for these users is confined to their missions on the server
    (before, a crafted query could read other missions' logs), and LogsQL
    pipes are for fleet roles only.
  - API change: `GET /api/v1/campaigns` and the Campaigns pages return only
    the campaigns of missions the key's owner can access; before, every API
    key saw all of them. `remove_github_app` now asks for a second-factor
    code.
- **Sign-in changes (B-5406, B-5405, B-5392, B-5393, B-5400).**
  - A password-reset request answers the same for every address (it no
    longer shows whether an account exists) and no longer crashes the
    sign-in page.
  - Adding an operator sends one invitation mail with a single-use link to
    choose a password.
  - The second-factor page `/totp-verify` is now an ordinary page with a
    normal form, so password managers can fill the code; the previous code
    window is accepted too. `/totp-callback` no longer exists.
  - Step-up asks for the code on the same page and then carries out the
    action, instead of sending you to another page.
  - Secrets shown once can be copied (backup codes can also be
    downloaded), and you must confirm you have saved them before the page
    lets you go on.
- **Deactivate a user (B-5399).** Admins can deactivate a user (new status
  `deactivated`; not yourself and not the last active admin). It ends the
  user's sessions and API sockets and revokes their API keys, stored tokens
  and OAuth refresh tokens; sign-in is refused, and a deactivated user who
  signs in with the right password is told the account is deactivated. Reactivating
  (`approve_user`) does not bring revoked keys back. `reject_user` now
  revokes the same way, and `set_role` refuses to take Admin from the last
  active admin. Destructive actions (drain, VM stop, backup, deleting a
  secret, superseding a ticket and others) now ask for a confirmation that
  names the target. On the server, VM, ticket, secrets and logs pages, error
  messages are now sentences instead of raw reasons.
- **First run and empty pages (B-5395).** Admins can add a mission from the
  Missions page (`/missions?new=1`; asks for a second-factor code). A blank
  install shows admins a "Getting started" checklist, and empty list pages
  suggest a next step. Databases shows only mission databases by default,
  with "Show other databases (N)". Cost opens on the current month.
- **Wording and components (B-5402, B-5403).** Sidebar labels, page titles
  and browser tab titles (`<label> · OpsCenter`) now match, and a glossary
  explains the terms. Renamed in the sidebar: Nodes → Servers, Datastores →
  Databases, Signal Intel → Logs, Data Vaults → Backups (now a tab), Crypto
  Keys → Secrets, Threat Detection → Host security, Operators → Users, Sys
  Config → System settings, Security → Account, Dispatch Audit → Audit. New
  in the sidebar: Incidents (with a count of unreviewed ones), Deployments
  and SLOs. Core uses ops-center-ui 1.2.0: headings are no longer
  upper-case, and pages are being moved to a shared time display (local
  time, UTC on hover; so far the Crons tab of a mission).
- **System settings has three tabs instead of six (B-5401).** Integrations
  holds GitHub, the fleet webhook and add-ons; Access lists every API key on
  the installation, with revoke; About shows the running version and the MCP
  endpoint. The tab is part of the address (`/settings?tab=access`) and old
  tab links still open the right place. The Display card and the Ansible
  path are gone: both only showed constants.
- **For contributors: new `ui_lint` gate step (B-5403).** It counts raw
  `<table>`, `class="btn"`, `class="badge"`, `Calendar.strftime` and text
  below 12px in templates, and fails if a count goes up. Today's counts are
  in `.ui-lint-allow`; lower them when you clean a page up, never raise
  them.
- **Memory search no longer crashes on keyword results (B-59).** Core now
  uses Recollect 1.0.4. With 1.0.3, on Postgres, a search whose results
  included keyword entries crashed when its context pack was formatted. When
  no embedding provider is configured, or it fails, every search is
  keyword-only, so `search_memory` and agent context building failed.
  Recollect 1.0.4 has no migration and no API change.
- **plug 1.21.0 (B-70)** fixes EEF-CVE-2026-155471 (Plug.Upload temporary
  files readable by other local users). plug 1.21 lowers its default
  request-body limit from 8 MB to 1 MB; the endpoint now sets 8 MB itself,
  so the limit stays what it was. A body over 8 MB now gets a 413 instead of
  a 500 (the webhook body reader crashed on it).
- **Sign-in mails no longer use Postmark templates (B-5407).** Password reset,
  sign-in link and confirmation mails were rendered from templates stored in
  the Postmark account (aliases `password-reset`, `magic-link`,
  `email-confirmation`). All four sign-in mails, the invitation included, now
  come from one template in this repository, through every provider. A
  deployment on Postmark sends the new mails after the upgrade; its stored
  templates are no longer used and can be deleted. An install that
  customised those Postmark templates loses the customisation.
- **The pages before the app are OpsCenter's own (B-5407).** `/sign-in`,
  `/reset`, `/password-reset/<token>`, `/confirm_new_user/<token>`,
  `/magic_link/<token>` and `/sign-out` keep their paths. Asking for a sign-in
  link moved from `/sign-in` to its own page, `/sign-in/link`. The sign-in
  and two-factor forms are plain pages on the shared layout, not LiveViews,
  which stops password managers filling the wrong form. An expired or used
  link shows "This link no longer works" with a way to ask for a new one.
  `GET /sign-out` is now a confirmation page; signing out is
  `DELETE /sign-out` (the sidebar's Sign out does this directly). No
  migration.

## v1.1.43

Upgrade core, ops-center-host and ops-center-builder together (the release
channel does this). No database migrations. Host and builder change only
their version.

- **Rename a project (B-67).** New MCP tool `rename_project` (arguments
  `project`, `name`) and a Name field in the mission settings form. A
  platform admin or the project's owner may use them (over MCP the tool is
  listed for admin keys; owners use the form). Only the display name
  changes: the config hash stays, nothing restarts or reconciles. Names are
  trimmed and at most 100 characters; each rename writes an `OperatorAction`
  row (`project_renamed`). No database migrations.

## v1.1.42

Upgrade core, ops-center-host and ops-center-builder together (the release
channel does this). No database migrations. Builder changes only its version.

- **Logs and alerts know the environment (B-64).**
  - Test projects and linked live projects get `OPS_CENTER_ENVIRONMENT`
    (`test` / `live`) and, for a linked pair, `OPS_CENTER_ENV_PAIR` (the
    live project's slug). **Each of them restarts in place once after the
    upgrade** (the config hash moves). Projects without an environment and
    live projects without a test project don't: their env is unchanged.
    `link_environments` / `unlink_environments` now also roll the change out
    to the test project.
  - Apps put the two values on every log line (`environment`, `env_pair`)
    once they run opscenter-runtime 1.6.0 or later. Nothing else changes for
    an app until it bumps.
  - `get_logs` and `get_vm_logs` take `environment` (`test`, `live`,
    `none`): with a project, that member of its pair; without one (get_logs),
    every project in that environment. Resolved from OpsCenter's records,
    so syslog-only apps and older runtimes are covered.
  - The mission page's TEST | LIVE switch keeps the open tab, so on LOGS it
    shows the other environment's logs. The LOGS panel names the
    environment and reads the same lines as `get_vm_logs`.
  - **A test project's alerts no longer page, except a total outage.** A
    paging rule's alert on a test project is sent as a notification (its
    metadata says `tier_capped_from: page`), and a P1 situation whose
    projects are all test notifies once instead of paging. A total outage
    (`all_replicas_down`: every replica of the project down) still pages,
    on both paths. Live and unset projects page as before.
  - Per-environment thresholds are a config hook, empty by default:
    `config :ops_center, OpsCenter.Monitoring.EnvironmentPolicy, thresholds:
    %{test: %{error_rate_min_count: 50, log_silence_min_daily_lines: 500}}`.
- **A sidecar mounted at the run user's HOME is chowned (ops-center-host, B-18).**
  With `APP_RUN_USER` set, the launch shim used to skip a writable path
  whose top directory the run user already owned, even when files below it
  were root's (for example, a disk written while the app still ran as root).
  It now also chowns the path when any direct child is not the run user's,
  and leaves a fully owned path alone, so later boots don't walk it.
  It takes effect on each VM's next recreate (a restart in place doesn't
  run the shim).

## v1.1.41

Upgrade core, ops-center-host and ops-center-builder together (the release
channel does this). Host and builder change only their version.

- **MCP log tools see syslog guests (B-61).** `get_vm_logs`, `get_logs(project:)`
  and `list_log_sources` now count a record as project X's app log when it
  carries `service: X`, or `app_name: X` from a VM whose hostname is
  `x-<12 hex>`. PHP and Node apps shipping over syslog (runtime before 1.5.0,
  or as fallback) show up under their project instead of under host units;
  host units of the same name (e.g. the `fusebox` daemon) stay out. The web
  UI already matched both fields. Nothing to do on upgrade.

## v1.1.40

> **First, mark every real site live (B-26).** From this release a project
> counts as a **test site** unless it is marked live: its app gets
> `OPS_CENTER_STAGE=test` (opscenter-runtime v1.4.1 or later turns that into
> a TEST banner, a `[TEST] ` tab title and `[TEST] ` mail subjects) and,
> once the `haproxy` role from this release has run, every response gets
> `X-Robots-Tag: noindex, nofollow`.
>
> 1. List your projects and decide which are real, public sites.
> 2. Mark each one: `set_project_environment(project: "<slug>", environment: "live")`.
>    Do it before the upgrade if your current release has the tool (B-57),
>    otherwise right after it. Platform projects need nothing.
> 3. Only then run `--tags haproxy` (one edge at a time, `--list-tasks` and a
>    dry run first). Until the role runs, the edge ignores the stage.
> 4. Check: `curl -sI https://<live domain>/ | grep -i x-robots-tag` prints
>    nothing on a live site and `noindex, nofollow` on a test site.
>
> Every app also restarts in place once after the upgrade, because its env
> gains `OPS_CENTER_STAGE`.

- **Hosts can have their own internal-API credential (B-39).** Nothing changes
  until you act; the shared `INTERNAL_API_TOKEN` keeps working. To move a host
  off it:
  1. Generate a random token per host and keep it in your secret store (the
     Ansible vault, keyed by host).
  2. Register its SHA-256 (never the token) with the `register_host_grant`
     MCP tool, or with
     `bin/ops_center eval 'OpsCenter.Release.register_host_grant("<server>", "<sha256>")'`.
  3. Put the token in the Ansible vault as `vault_host_grants["<server>"]`
     and run the `fusebox` role with `--tags env`, one host at a time
     (`--list-tasks` and a dry run first). The role writes
     `OPS_CENTER_HOST_GRANT` into fusebox's env only when the host has one,
     and fusebox from ops-center-host v1.1.40 sends it.
  4. Each remaining shared-bearer caller is logged once an hour per route
     and address as `internal shared bearer used route=… ip=…`. When that
     log is quiet, set `INTERNAL_API_SHARED_BEARER=refuse`.
  A host grant only works for its own server on the routes that name one
  (host facts, watched units, network pools, artifact inventory).

- **Stage: test unless marked live (B-26 part B).** `OPS_CENTER_STAGE` is
  `production` for a live or platform project and `test` otherwise, on every
  stack, and `Project.config` can't override it. The edge's
  `/etc/haproxy/stage-live.map` lists the live backends (`be_<slug> live`);
  `ft_https` sends `noindex` for every other project backend
  (`haproxy_test_noindex: true`, the default). The project page and
  /missions show the stage: LIVE, TEST, TEST · UNMARKED or PLATFORM. The
  banner comes with opscenter-runtime v1.4.1 or later: automatic for Laravel
  and Flask; `OpsCenter.Runtime.StagePlug` for Phoenix;
  `Stage::startOutputBuffer()` for plain PHP; `stageBannerProps()` /
  `stageTitle()` in a per-request layout for Next.js. Skip v1.4.0: on Laravel
  its rewrite replaced the response's view.
- **Dev secrets for the coding agent (B-19).** New grant type
  `:dev_secrets_reader` and endpoint `POST /api/internal/dev-secrets/:slug`,
  returning only a project's `dev/<slug>` secrets. Off until the Agents
  add-on's project has `DEV_SECRETS=enabled`; the agent side ships with
  ops-center-agent. See docs/addons.md, "Dev secrets for the coding agent".
- **A persistent disk for a project (B-18).** `set_project_resources` takes
  `sidecar_path`: a host zvol (`/dev/zvol/<pool>/<name>`) attached as the
  VM's `/dev/vdb`, or `none` to detach it. One project per device; the tool
  refuses a device another project or placement already holds. Setting it
  makes the project recreate-swap, so its next deploy recreates the VM. Set
  any `SIDECAR_MOUNT` config key first, so the VM redeploys only once.

## v1.1.39

Upgrade core, ops-center-host and ops-center-builder together (the release
channel does this).

- **Next.js builds: NEXT_PUBLIC_* config is checked (B-6, builder).** Number
  values now reach `npm run build` as strings (they were dropped). A
  `NEXT_PUBLIC_*` key with an invalid name, or with a value that is not a
  string or number, fails the build and names the key. A `NEXT_PUBLIC_*` key
  delivered as a build secret fails the build too, since Next.js would inline
  it into the browser bundle. Check nextjs projects' config before upgrading
  the builder.
- **Test and live environments (B-5260 to B-5264, B-5302).** Three
  migrations run on upgrade: project environment fields, anonymise rules on
  build artifacts, and `migrate_requested_at` on project intents. New MCP
  tools: `link_environments`, `unlink_environments`, `promote_to_live` and
  `refresh_test_from_live`.
  - Pair a test and a live project with the TEST | LIVE switch on the
    mission page or `link_environments`. Nothing changes for projects you
    don't pair.
  - Going live is a wizard and readiness page that ends in a proposal a
    person approves.
  - "Promote" sends live the exact build test ran.
  - "Refresh test from live" dumps live's database, anonymises it with the
    rules the project ships next to its migrations, and swaps it into test's
    database. It refuses when a table or column holding personal data has no
    rule (see `docs/anonymisation.md`).
  - MySQL/MariaDB is dumped with `mariadb-dump`; Postgres as `postgres` over
    SSH on the Patroni leader, and the dump never leaves that host.
  - Nothing to do on upgrade. Before the first refresh, check that the
    project's anonymise rules cover its schema.
- **Deploy keys match only their own repo (B-5, builder).** A private
  `git:` dependency must be written with `.git` at the end to use its deploy
  key. `github:` dependencies already are, and a project's own repo URL works
  in any form.
- **MySQL backups from the database voter host (B-45).** Opt-in: set
  `db_backup_mysql_enabled=true` and run `deploy-backups.yml`. The async
  replication tools now refuse Group Replication members, and an alert names
  tables that can't join the group. Nothing changes until backups are on.
- **App reachability in deployment_status (B-38).** Rows gain
  `app_reachable`, `app_last_heartbeat_at` and `app_probe_status`.
  `AppHeartbeatStale` can now also fire for a replica whose app never
  reported, when the host probe reads `no_ip` or `http_error`. Nothing to do.
- **Faster recovery from a failed migrate (B-8).** An in-place config apply
  whose `bin/migrate` or restart fails is now retried 15, 30 and 60 s later
  instead of after the 300 s in-flight cap. A new paging alert,
  `ApplyMigrateFailed`, fires while a placement's latest apply in the last 15
  minutes failed that way; the message carries the error tail with secrets
  masked. Runbook: `infrastructure/runbooks/apply-migrate-failed.md`. Nothing
  to do on upgrade; route the alert like other deploy pages.
- **Host agents reach OpsCenter over the mesh first (B-40, host).** Host
  facts, watched units, security events, the artifact inventory and
  telemetry try local ops_center VMs, then peers over the mesh, then the
  configured public URLs (the heartbeat pump's order). No config change.

- **cron.yml declares command and check-in crons (B-55).** File entries may
  carry `command`, `grace_s` and `alert_on_skip`; a command entry without a
  timeout gets 300 s as with `set_cron`. The builder accepts the new blocks
  from its matching release; build with a builder and OpsCenter that both
  have B-55, since an older OpsCenter refuses the new keys (shown on /drift).
- **Repo and branch are platform-admin fields (B-30).** A project owner or
  admin member who is not a platform admin can no longer change a project's
  `repo` or `branch`, in the browser or the API. Platform admins change them
  on the project's Settings tab (Source panel): review the change, then
  confirm with a fresh two-factor code. Saving does not deploy; the new repo
  needs its deploy key and webhook, and the old repo's should be removed. The
  change shows on the project's timeline (field names only). Agents still
  have no path to it.
- **Add-on edge project is picked from existing projects (B-14).** Settings →
  Add-ons offers a select instead of free text, and `Addons.create` refuses a
  slug that isn't a project. An edge that can't take `paths.map` yet is
  reported once (and on the add-ons screen) instead of a warning every 30 s.

- **The Agents add-on's GitHub token toggle is now `GITHUB_MINT` (B-5306).**
  `GITHUB_TOKEN_MINT` (v1.1.38) is refused by `set_config_key` because its
  name reads as a secret, so it could only be set in the UI. Set
  `GITHUB_MINT=enabled` instead; the old name keeps working, so nothing to do
  for a project that already has it.

- **The GitHub App asks for what the Agents add-on needs (B-54).** With the
  Agents add-on enabled, the App's manifest adds contents, pull requests and
  commit statuses at write, and checks at read; without it, nothing changes. A new App gets them
  when it is registered. An existing App's owner adds them on GitHub and the
  installation's owner accepts them: Settings → GITHUB → "Permissions" shows
  what's missing and links to both steps (docs/github-app.md). Until then the
  token endpoint answers 409 `permission_not_granted` instead of 502
  `mint_failed`. No migration.

- **APP_ENV follows the project's environment (B-57).** For laravel and
  php_plain, a project with `environment: test` now runs as
  `APP_ENV=staging`, or as its `app_environment_name` when one is set.
  Live projects and projects without an environment keep
  `APP_ENV=production`; their env and config hash are unchanged, so they
  don't re-apply on upgrade.
  - **Test projects re-apply once on upgrade**, because their rendered
    APP_ENV changes. Before upgrading, check each test project's
    environment-keyed config: Horizon `environments`, environment-specific
    service providers, `->environments([...])` in the schedule. That
    config must know "staging" (or set the name the app expects with
    `set_project_environment`), or its queue workers won't start.
  - **Migration `b57_app_environment_name`:** adds the nullable column
    `projects.app_environment_name`. Additive.
  - **New MCP tool `set_project_environment`** (admin, audited as
    `project_environment_set`): marks an existing project test, live or
    neither, with an optional test name.

## v1.1.38

Upgrade core, ops-center-host and ops-center-builder together (the release
channel does this). Core needs host v1.1.38 for command crons (B-44), background
processes (B-46) and reboot waves (B-47), and builder v1.1.38 for the
repository cron file (B-43).

Migrations, all additive: the cron batch (below), `b46_background_processes`,
`b5299_actuation_leases` (new table `actuation_leases`) and
`b35_public_endpoint_status_error_text` (`public_endpoint_status.error`
becomes `text`).

- **Cron batch (B-21, B-42, B-43, B-44): migrations.** Four migrations,
  all additive: `crons` gains `alert_on_skip` (B-21), `grace_s` and a nullable `path` (B-42),
  `source` (B-43) and `command` (B-44); `cron_runs` gains
  `exit_code`; `build_artifacts` gains the parsed `cron_file`.
- **Check-in crons (B-42).** `set_cron kind: "checkin"` declares a job the
  app runs itself; it reports each run to
  `POST /api/internal/crons/<name>/checkin` with its `HEARTBEAT_TOKEN`
  (runtime helpers `checkin` / `with_checkin`). New alert `CronCheckinLate`,
  in shadow until 2027-01-07 like the other cron alerts.
- **Repository cron file (B-43).** Upgrade ops-center-builder together with
  core: the builder validates `.opscenter/cron.yml` and reports it with the
  artifact, and a deploy then syncs the project's file-managed crons. Builds
  from an older builder carry no file, so they have no file-managed crons.
- **CRONS tab (B-21).** Admins create, edit, delete, pause, resume and run
  crons on the project page; everyone with project access sees them and
  their history.
- **Command crons (B-44).** A cron can now run a declared command in a VM
  (`set_cron kind: "command"`, see docs/crons.md). One migration: `crons`
  gains `command` and `path` becomes nullable; `cron_runs` gains
  `exit_code`.
  - Upgrade the control plane and the host agent together, then declare
    command crons. A host agent without `run_cron_command` is recorded as
    "not started: host_agent_too_old" on every replica, and nothing runs.
  - A VM stop (deploy, recycle) now first sends SIGTERM to cron commands
    running in it and waits up to `cron_drain_grace_ms` (host agent config,
    default 30 s). Such a run is recorded as `interrupted` and is not run
    again.
  - Laravel apps: the reference shim no longer starts `schedule:work`.
    Declare one `php artisan schedule:run` command cron (every minute,
    `timeout_s: 120`, `overlap: allow`) and remove `schedule:work` from the
    app's own shim in the same release, or both schedulers run.
- **Background processes (B-46).** Migration `b46_background_processes`:
  two new tables (`background_processes`, `background_process_states`),
  additive.
  - Upgrade core and the host agent together. Until a host runs the new
    agent, core records its processes as `host_lacks_process_support`
    (visible in `list_processes` and on the PROCESSES tab, and raised by
    `background_process_down` once its shadow period ends) and changes
    nothing on that host.
  - Apps that start workers in their shim (restart loops for Horizon or
    `queue:work`): declare them with `set_process`, then remove the loops from
    the shim in the same app release, or the workers run twice. See
    `docs/background-processes.md`. A VM stop now also stops declared
    processes gracefully (stop_signal, stop_seconds, then SIGKILL) before the
    app's own stop.
- **Reboot waves and MySQL/Redis (B-47).**
  - **Upgrade ops-center-host together with core, before the next reboot
    wave.** A wave now asks every host agent for its MySQL and Redis state
    (`Fusebox.DbCheck`). It refuses with `host_agent_outdated` while any host
    runs an older agent, also on fleets without MySQL Group Replication or Redis
    Sentinel. The release channel rolls the host agent out first, so a normal
    rollout needs nothing extra.
  - On fleets with a MySQL group or Sentinel, the `dbcheck` role must run again
    (`opscenter-dbcheck` gains its loopback listener for the host agent). Run
    it before the next wave. Until then, a MySQL fleet's wave refuses with
    `mysql_facts_unreadable`, and a Sentinel-only fleet's wave cannot see Redis
    and would not move its master first.
    Runbook: `sql-redis-failover.md`, section "Reboot waves (B-47)".
- **Edge access logs keep paths, not query strings (B-33).** The HAProxy
  template logs `%HP` (path) instead of the full request line, and only the
  part of the Referer before `?`. Tokens in URLs no longer land in the edge log
  or VictoriaLogs. This is an Ansible role change: it takes effect when the
  `haproxy` role runs, not with the release channel's rollout.
- **Redis eviction policy is a role variable (B-50).** `redis_maxmemory_policy`
  (default `volatile-lru`, unchanged). Fleets with job queues on Redis should
  set `noeviction`. Changing it restarts Redis, so roll it like any Redis
  change.
- **Rollouts no longer stall behind a slow config apply (B-5299).** Core: a
  host RPC no longer runs inside a database transaction; a lease row in
  `actuation_leases` keeps two actuations of one placement apart, and an RPC
  timeout now backs off after its first occurrence, so other projects get
  turns. Host: control-plane locks are no longer force-released at 120 s (they
  hold up to 15 min), a config apply's restart is bounded at 240 s, and the
  generic (non-Elixir) restart now runs `bin/migrate` with a 480 s limit, the
  prestart hook with 240 s, and the daemon start with 60 s, with output in the
  release's tmp dir. **A generic app whose migrations take longer than 8
  minutes now fails the restart instead of hanging; run long migrations
  separately.** Otherwise nothing to do.
- **Config-only applies skip `bin/migrate` (B-51)** unless a database setting
  changed: a key starting with `DATABASE_`, `DB_`, `MYSQL_`, `MARIADB_`,
  `POSTGRES_` or `PG` that differs, appears or vanishes, or there's no readable
  previous env. Core sends the prefixes and the host agent decides, so both need
  v1.1.38; an older host migrates as before. Nothing to do. If an app keeps its
  database setting under another key name, its config changes won't migrate:
  add the prefix in core (`@db_env_prefixes`).
- **Head poller skips platform projects pinned to a release tag (B-5301).**
  The `GitHubHeadPoller: checked N project(s), 3 failed` warning every five
  minutes on release-channel installs stops. Nothing to do.
- **The builder reports an app's `.opscenter/anonymise.yml` with each build
  (B-5263).** Core stores it from v1.1.39 on; until then nothing reads it, and
  apps without the file are unaffected. Nothing to do.
- **The Agents add-on can get narrow GitHub tokens from OpsCenter's GitHub
  App (B-54).** `POST /api/internal/github-token`, for one repo that some
  project uses, with contents, pull_requests or statuses at read/write and
  metadata at read. App mode only. Off until an add-on project sets
  `GITHUB_TOKEN_MINT=enabled` (it then gets `OPS_CENTER_GITHUB_TOKEN_GRANT`).
  The App doesn't request contents, pull_requests or statuses write yet, so a
  write token is refused at GitHub (`mint_failed`) until a later release adds
  those permissions.
- **Probe errors longer than 255 characters are recorded (B-35).** They were
  dropped with "failed to record status"; now kept, cut at 1000 characters.
- **Jira: the OpsCenter footer is stripped after a description is edited in
  the Jira UI (B-48).**
- **Memory search survives an embedding-provider outage (B-56).** Recollect
  1.0.3: search falls back to keywords instead of failing when the embedding
  provider refuses (402, 429, timeout). No migration.

## v1.1.37

No migration. Builder and host have version-only changes.

- **GitHub access through a GitHub App (B-5292).** Settings → GitHub can
  register this installation's own GitHub App from a manifest and adopt its
  installation. OpsCenter then uses one-hour installation tokens that belong
  to the app's installation, not to a person. Nothing changes until an admin
  sets the app up: existing installs keep their OAuth token. With the app
  installed, new projects get no per-repository webhook (the app's webhook
  delivers pushes); deploy keys are unchanged and existing hooks keep working.
  See `docs/github-app.md`.
- **A GitHub credential that GitHub refuses is reported everywhere.** The
  release channel, the head poller, project setup and the Settings check raise
  `github_token_rejected` (runbook `github-token-rejected.md`), and Settings
  shows "GitHub refuses the token: reconnect GitHub". Connecting GitHub logs a
  warning when GitHub hands out an expiring token (a GitHub App with
  user-token expiry on: 8 hours).
- Release channel: when GitHub refuses the stored token (401), the tag check
  retries without it on the public repos and raises a `github_token_rejected`
  alert (runbook `github-token-rejected.md`) instead of failing silently.
  (B-41)

## v1.1.36

No migration. Builder and host should be updated together, as with every
release.

- **MySQL and Redis fail over by themselves (B-31).** A fleet with the MySQL
  engine and three or more members (compute hosts plus db voters) now runs
  MySQL Group Replication and Redis Sentinel, with the db voter as the third
  vote, the way Patroni already runs PostgreSQL. HAProxy on each compute
  host routes `:3306` and `:6379` to whichever member `opscenter-dbcheck`
  (new, port 8011 on the mesh) reports as primary. Runbook:
  `infrastructure/runbooks/sql-redis-failover.md`. To stay on the async
  pair, set `mariadb_group_replication: false` and `redis_sentinel: false`.

  Before the first run:

  1. **Set `mariadb_engine` in `group_vars/all.yml`**, not only for
     `compute`: the db voter needs it too. The role refuses a voter whose
     engine differs.
  2. **Run the `nftables` role** on every host first (`--tags nftables`).
     It opens 33061 (Group Replication), 26379 (Sentinel) and 8011 between
     hosts, and on the db voter also 3307 and 6380. Guests cannot reach
     them.
  3. Plan a quiet few minutes. MySQL writes stop between the old primary's
     restart and the group's creation. Redis is unavailable for about 40 s
     while the old primary restarts (its start wrapper waits 30 s for a
     Sentinel quorum that cannot exist yet, then starts on its own data),
     and refuses writes (`NOREPLICAS`, `opscenter-dbcheck` 503) for about
     10 s while the second compute host restarts and resyncs (lab
     rehearsal: 37 s and 9 s). Each host's Sentinel is set up before its
     Redis restarts, so from the second host on the instances find a
     quorum at once. Sessions and queues see errors meanwhile.
  4. If you ever failed Redis over by hand, nothing to do: a new Sentinel
     is seeded with what a quorum of Sentinels says, else with the one
     instance that is a master with a replica connected, else (a fleet
     with no data: every member an empty master or with nothing on disk)
     the first compute host; never from the inventory. Every member must
     be reachable. In
     any other case the play stops before changing anything.

  Then run `site.yml --tags mariadb,redis` **without `--limit`** (the group
  play needs every member). It installs Podman on the db voter, converts the
  async pair in place (the old primary creates the group with its data, the
  old replica catches up incrementally, the voter joins empty and copies
  the data), starts a Sentinel on every member and re-renders both HAProxy
  frontends. A second run changes nothing. Check with
  `playbooks/sql-redis-failover-drill.yml -e victim=<first compute host>`.

  New alerts: `mysql_group_degraded` (no primary: critical; fewer than three
  ONLINE members: warning) and `redis_replication_degraded` (no master or
  two masters: critical; a master without replica or a broken link:
  warning). `MariaDBAdmin.replication_status/1` ignores Group Replication's
  own channels, so provisioning and the database sweep keep finding the
  primary.

## v1.1.35

No migration. Builder and host should be updated together, as with every
release.

- **Project crons (B-21): the public edge refuses cron paths only after the
  `haproxy` role has run.** The control plane writes
  `/etc/haproxy/cron-deny.map` on every edge from the first boot of this
  release, but HAProxy only uses it once the role from this tag has added the
  rule to `ft_https` (`haproxy_cron_deny: true`, the default).
  - Run `--tags haproxy` on every edge, one host at a time, after checking
    `--list-tasks` and a dry run.
  - Then open /drift: the "Edge: cron paths refused" panel must show every
    edge in sync. "Not enforcing" means the edge has not loaded the rule (or
    did not answer).
  - Until then a non-public cron path is still served through the public
    edge; the cron's trigger secret (`secret_env`) is what protects it. Set
    `secret_env` on every non-public cron; `set_cron` warns when it is missing.
- **Crons: no response bodies in logs or run rows.** The runner used to keep up
  to 200 characters of the app's answer. It now keeps the HTTP status and the
  error class only.
- **Crons: a connection reset is final.** The runner no longer moves to the
  next replica on `econnreset` or a closed connection, because the app may
  already have run the job.
- **B-34: a `:bundle` secret change reaches the running VM without a
  recycle.** `apply_config` re-seals the VM's boot bundle and now commits it
  before the restart, so the restarted VM reads the new secret (before, it
  could read the old bundle and needed `recycle_vm`).
  - A re-seal that fails now stops `apply_config` before the restart and shows
    as drift; the Loop retries. Before, the VM restarted on stale secrets and
    reported success. A binding whose secret row is missing therefore blocks
    that project's config changes until it is fixed.
  - The bundle now commits before `apply_config`'s outcome is known: if the
    health gate rolls back, only the env file goes back, not the bundle.
  - `setup_github` also activates an existing staged build-agent binding for
    the project's deploy key.
- **B-36: tenant domains get their certificates automatically.** Before, only
  the project domains API requested one; a project onboarded through OpsCenter
  got routing but HAProxy's default certificate.
  - A certificate is requested when a provisioned project's `domain` or
    `domains` gain a name, and when a project becomes provisioned.
  - The 6-hourly certificate check now notices a name served with another
    certificate, records it as an error (not the other certificate's expiry)
    and requests one. Projects already provisioned are covered by it, within
    about 6 hours of the upgrade; no console step is needed any more.
  - Skipped: wildcards, `_` names, names with no dot, IP literals, reserved
    suffixes (`.internal`, `.local`, `.lan`, `.localhost`, `.test`,
    `.invalid`, `.example`), internal-audience and platform projects (their
    certificates still come from the `haproxy` role), and names with a
    covering certificate valid for more than 30 days.
  - Expect a new `tls_certificate_expiring` "never read successfully" alert
    for each tenant name served with the wrong certificate, including names
    whose DNS does not point at us yet. It clears once the certificate is
    issued.
- **B-37:** A server added to a project's `target_servers` after provisioning
  now gets its address pool on demand, before the VM starts, no re-provision
  needed. The static `vm_ip` is used only if it lies in that server's fc-bridge
  /24; otherwise the VM fails closed with no address (error log), instead of
  booting with another server's IP. Pool carving takes an advisory lock and
  commits outside the reconciler transaction, so two projects can't get
  overlapping blocks. A replica that already booted with a wrong address keeps
  it until it is recycled: run `recycle_vm` after the upgrade.

## v1.1.34

No migration. Builder and host should be updated together, as with every
release. Nothing changes on a host until you opt in to Mailpit.

- **Mailpit, a test-mail catcher for guests (#107, B-25). Opt-in, off by
  default:**
  - Enable it with `mailpit_enabled: true` (role `mailpit`) and
    `nftables_mailpit_enabled: true` (role `nftables`).
  - Then run `--tags nftables` first and `--tags mailpit` second, one host at
    a time, with the same `--limit` for both. Check `--list-tasks` first:
    `--tags nftables` can also match the security and firewall plays, which
    include a voter's ruleset.
  - Afterwards, on every compute host, the HAProxy stats socket
    (`show stat`) should list `be_mailpit_smtp` as UP. On hosts other than
    `mailpit_host`, that check covers the path over wg0 to port 1026.
  - One container runs on `mailpit_host` (default: the first compute host).
  - Guests on every compute host send to their local bridge gateway, port
    1025, with any login.
  - The UI listens only on loopback of `mailpit_host`; reach it with an SSH
    tunnel.
  - It is for test data only. See `docs/infrastructure.md` (Mailpit).
  - To retire it, set `mailpit_enabled: false`. The data directory is kept.
- **`setup_github`, an admin MCP tool (#106, B-24):**
  - It sets up, or checks, a project's read-only deploy key and its push
    webhook, through the GitHub account connected under Settings. That
    account must be admin on the repo.
  - It is safe to run again: a key or hook that is already there is kept.
  - It works for projects provisioned before GitHub was connected.
  - Keys added by hand are listed in the result and never removed. Remove
    them on GitHub once a build has cloned with the new key.
  - With the webhook on (the default), a push to the project's branch starts
    a build and deploy. Use `webhook: false` to skip it.
  - To rotate: run `rotate_key: true`, build once, then run
    `prune_previous: true`. The two together are refused, because the build
    agent still needs the previous key until it reloads.
  - First provisioning goes through the same code. It now works with
    `git@github.com:o/r.git` and `https://github.com/o/r` repos, which it
    passed to the API raw before.
- **GitHub webhook deliveries match the repo URL (#106, B-24):**
  - `VerifyGitHubWebhook` and the webhook controller find the project by
    owner/repo in any URL form, ignoring case. If that fails, they fall back
    to slug == repo name.
  - Before, a project whose repo is a URL and whose slug differs from the
    repo name got 401 on every delivery.
- **Jira sends an issue type on create (#109, B-28):**
  - `TICKET_JIRA_ISSUE_TYPE` is optional; the default is `Task`.
  - Jira Cloud rejects a create without one, so every outbound create failed
    with 400 before.
  - Set the variable if your Jira projects have no `Task` type.
- **Inbound ticket refreshes no longer push back (#113, B-32):**
  - An inbound refresh (webhook or poll) strips OpsCenter's own
    `OpsCenter B-NNN` footer from the body.
  - It does not enqueue an outbound push, so the footer can no longer echo
    or grow.
- **The sidebar footer shows the running release (#110, B-5229):**
  - The label reads `v1.1.34 · <commit>` for a signed-in user.
  - When the commit or tag is unknown, it shows the artifact hash or `dev`.
  - It comes from the running artifact, not from the release channel's last
    rollout.

## v1.1.33

No migration. Builder and host should be updated together, as with every
release. **After upgrading, run the roles in this order, one host at a time:
`--tags apparmor`, then `--tags haproxy`, then `--tags pg-replica-proxy`.**
Check `--list-tasks` first: the tags also cover other plays.

- **`/api/internal` is served at the edge only to fleet machines (#98,
  #102):**
  - What changes: the public HAProxy edge answers `/api/internal/*` with 404
    for any source that is not a fleet machine, whatever bearer it sends.
  - Allowed: every inventory host's `ansible_host` and `floating_ip`, every
    `fc_bridge_subnet`, `nftables_mesh_cidr`, loopback, and
    `haproxy_internal_api_extra_sources`.
  - Turning it off: `haproxy_internal_api_fleet_only: false`.
  - `/runtime-upgrade` joins the edge deny list.
  - Before running the haproxy role, check the HAProxy log for
    `/api/internal/` requests and confirm every legitimate source is in that
    list, for example an external monitor or a proxy in front of the edge.
    A host that makes outbound calls from a provider failover IP needs it set
    as `floating_ip` in the inventory.
- **Shared internal token: rotation without an outage (#98):**
  - `VerifyInternalToken` also accepts `INTERNAL_API_TOKEN_PREVIOUS` while it
    is set.
  - An explicit `INTERNAL_API_TOKEN` binding is no longer overwritten by the
    running process's own value.
  - The procedure is in `infrastructure/runbooks/secret-rotation.md`.
  - Rejected requests and grant use record the connection's address, not the
    first `X-Forwarded-For` entry.
  - The witness playbook takes its core peers from the inventory.
- **Builder: no fallback to the shared token (builder #48):** the builder
  authenticates only with its own build-worker grant
  (`OPS_CENTER_BUILD_TOKEN`). Core issues that automatically to projects with
  `BUILD_WORKER=enabled`. If an install still sets
  `BUILD_API_SHARED_BEARER=allow` because its builder used the shared token,
  check that the builder project has `BUILD_WORKER=enabled` before upgrading.
  Without the grant, the builder skips its control-plane calls with a warning.
- **Host: Fusebox `/ping` and `/metrics` answer only the host itself (host
  #52):** guests get 403. Internal sends without a token are skipped with a
  warning.
- **Read-replica proxy can prefer a replica over the leader (B-5210, #99):**
  - Opt-in: set `pg_replica_proxy_prefer_replica` to `"in_site"` or
    `"any_site"`. The default `"off"` renders exactly as before. Quote it:
    a bare `off` is a YAML boolean, and the role refuses it.
  - When set: reads go to a confirmed streaming replica while one is UP, and
    otherwise fall back to the existing backend, leader included.
  - `any_site` sends reads to another site before it uses the local leader.
    Use it only where the sites share a fast link.
  - Enabling it restarts the proxy once (ReplicaRepo connections reconnect).
    The AppArmor profile gains a rule for the follower check, so run the
    apparmor tag first.
  - Known: after a restart HAProxy treats servers as UP until their first
    check, so for a few seconds connections can reach a member the check
    would refuse (the leader, or a `noloadbalance` voter) before they are
    moved. The single-backend setup had the same window (B-5218, open).
- **AppArmor haproxy profile: start, reload and deploy rules (B-5219, #103):**
  - The profile now covers the socket bind sequence (`haproxy.sock`,
    `haproxy-master.sock`, `pg-replica-proxy.sock`), DMI reads at start, and
    Ansible's `haproxy -c` validation from `~/.ansible/tmp`.
  - Complain mode is unchanged, so nothing changes for a running install.
    These are the cases `docs/host-os.md` listed as missing before enforce
    mode.
- **`set_binding` activates a staged binding (B-20, #101, #104):**
  - Calling it for an env var that already has a binding updates that binding
    in place. This includes one staged inactive by `stage_secret`.
    Previously it failed with an internal error.
  - Without `via`, an existing binding keeps its delivery; a new one is
    `bundle`.
- **Next.js artifacts ship the repository's `bin/` (B-12, builder #46):**
  - Non-BEAM guests start through `/opt/app/bin/<slug>` and run
    `/opt/app/bin/migrate`.
  - Next.js artifacts now include the repository's top-level `bin/`, file
    modes kept. Before, they had no start script.
  - The reference shim is in `infrastructure/firecracker_image/files/shim-examples/nextjs.sh`
    (see `docs/profiles.md`).

## v1.1.32

No migration. Builder and host should be updated together, as with every
release. The host has no changes besides its version.

- **Boot tokens are committed before the VM asks for them (B-16):** the
  reconciler holds one transaction across a VM start, including the Fusebox
  call. The boot token used to be written inside it, so a VM that booted
  during that call asked for its secrets before the token existed for anyone
  else and got "unknown token" until the call returned, plus a retry delay
  (about 4 minutes on a slow start). The token is now saved in its own
  transaction as soon as it is issued. If that save fails or takes longer than
  30 s, the start is reported as an error and the reconciler keeps running.
- **Traffic pages read history from the replica (B-5196 step 3):** with
  `enable_read_replica: true` on the ops_center project, each traffic read is
  split at a cutoff. Older buckets come from the replica; the window the
  rollups may still rewrite (the last 30 minutes for 5-minute buckets, 3 hours
  for hourly, 2 days for daily) comes from the primary, so a page re-read right
  after a rollup never misses the new bucket. Without the replica everything
  reads from the primary, as before.
- **AppArmor: the HAProxy profile covers the read-replica proxy (B-5198):**
  the profile attached to `/usr/sbin/haproxy` also confines
  `pg-replica-proxy.service`, whose health check was outside it. In complain
  mode that logged every check; in enforce mode every replica would show DOWN.
  The profile now allows the check (`pg-replica-check` and
  `patroni-quorum-leader` under python3), the proxy's pid file and stats
  socket, and a few start-up reads. **After upgrading, run the AppArmor role
  once** (`--tags apparmor`), one host at a time, and check that the replica
  backends stay UP. Still to handle before enforce mode: Ansible's
  `haproxy -c` validation, which reads its temp file from `~/.ansible/tmp`
  (see `docs/host-os.md`).
- **Builder: shared toolchain code (B-18):** the build agent now uses the
  toolchain code in `opscenter-runtime` v1.1.5, which the coding agent shares.
  Composer PHP versions count only when they name a single minor version
  (`8.3`, `8.3.*`, `~8.3.0`). A range (`^8.2`, `>=8.1`) gets the default PHP,
  8.4, rather than the lowest version it allows. `.tool-versions` still takes
  precedence. A project that relied on a range picking an older PHP should pin
  it in `.tool-versions` or as `8.x.*` in `composer.json`.
- **Test fix (B-5199):** the metrics throttle test no longer straddles a
  limiter window.

## v1.1.31

No migration. Builder and host should be updated together, as with every
release. The builder has no changes besides its version.

- **HAProxy reloads from Ansible and certbot go through Fusebox (B-5194):**
  - The role writes `haproxy-base.cfg`, but HAProxy runs `haproxy.cfg`, which
    Fusebox assembles from it. The role's handler and the certbot hook used a
    plain `systemctl reload`, which reloaded the old assembled file: base
    changes (such as the add-on mount block) did not take effect, and server
    addresses Fusebox had changed since went back to old values (about 20 s
    DOWN until Fusebox repaired them).
  - New script `/usr/local/sbin/haproxy-reassemble`: Fusebox reassembles,
    validates, saves the server state and reloads. On a host without Fusebox
    yet it does a plain reload; if Fusebox fails it exits 1 rather than load
    the stale file. The handler and the certbot hook call it, and the base
    config task now notifies the handler.
  - **After upgrading, run the HAProxy role once** (`--tags haproxy`; check
    `--list-tasks`, the tag also covers other plays) to install the script and
    the new handler. Upgrade the hosts first: the script calls Fusebox's
    `assemble_and_reload(force: true)`. That run already reloads through the
    script when an HAProxy file changed. If it reports no change, run
    `haproxy-reassemble` once on each edge so the assembled `haproxy.cfg` is
    rebuilt from the current base. Reload HAProxy with the script from now
    on, never with `systemctl reload` by hand.
  - Fusebox writes the server-state file only from a real `show servers state`
    dump (host).
- **Generated `SECRET_KEY_BASE` is 86 characters (B-15):** Phoenix's cookie
  session store needs at least 64 bytes; keys generated before were 43, and
  every login to such a Phoenix project failed with a 500. Existing short keys
  are not replaced automatically (tokens and data derived from the key would
  break): provisioning logs a warning that names the secret, and you set a new
  value on the secrets screen.
- **Read replica for ops center's reports (B-5196):** a read-only
  `ReplicaRepo` and `ReadRepo` (replica first, falls back to the primary).
  The change-failure report, step timings, `mcp_tool_usage`, the insight
  replay and the project metrics panel read through it. Traffic pages still
  read from the primary. Off until you set `enable_read_replica: true` in the
  ops_center project's config and deploy. If the replica cannot be reached,
  reads fall back to the primary, and a `[:ops_center, :read_repo, :fallback]`
  event and a warning say why (for example pg_hba on the replicas).

## v1.1.30

No migration. Builder and host should be updated together, as with every
release. The builder has no changes besides its version.

- **VM console logs, per project (B-5179):**
  - Since v1.1.29 each VM's serial console was forwarded to the log store
    raw, with ANSI codes, unredacted, and mostly as a second copy of what BEAM
    apps already ship. Fusebox now forwards it only as the control plane
    decides, per VM, and redacts every forwarded line (ANSI and control
    characters, password/secret/token values, `Authorization` headers, URL
    passwords, common token shapes, key lines). Redaction is best effort.
  - Three modes: `all` (every line), `system` (everything except the app's
    own logger lines: kernel, start-script and crash output still arrive) and
    `off`. Defaults by stack: phoenix/otp get `system`, every other stack gets
    `all`. Set `console_logs` in a project's plain config (`"all"`,
    `"system"`, `"off"`, or `true`/`false`) to override.
  - The mode takes effect at each VM's next start. `FUSEBOX_FORWARD_SERIAL_LOGS=on`
    on a host still forwards every line of every VM there.
  - The console's `service` tag no longer carries the artifact hash, so its
    lines sit under their project.
- **Add-on path mounts without the static edge (B-13):**
  - New HAProxy role variable `haproxy_addon_mounts` (default `false`).
    Set it to `true` and run the haproxy play to mount add-ons (for example
    `/agents`) on the file-model edge; ops center fills `paths.map` when
    `ADDON_EDGE_MOUNTS=true`. The static edge keeps its mounts as before.
  - Fusebox now also writes runtime maps to their files, so a reload keeps
    them.
  - With mounts on, the sidebar shows an add-on's links only while its mount
    is live, and Settings → Add-ons shows "mounted at /x" or why not (mounts
    off, no edge project, invalid path, path used by ops center, not healthy).
- **The tap pruner skips a tick it cannot trust (B-5177):** when the VM scan
  or the registry lookup fails, it deletes nothing and keeps its two-strike
  count, instead of treating every tap as unowned.
- **SSH connect timeout (B-5178):** `ssh_exec`, `ssh_exec_streaming` and
  `scp_to` connect within the caller's timeout (at most 10 s), not always
  10 s.

## v1.1.29

No migration. Builder and host should be updated together, as with every
release.

- **Next.js stack works end to end (B-12):**
  - With Prisma, the artifact carries `prisma/schema.prisma`,
    `prisma/migrations` and the Prisma CLI. The reference shim migrates with
    `node node_modules/prisma/build/index.js migrate deploy`, because the guest
    has no `npx`. Projects with their own `bin/<app>` should do the same.
  - The bundled `queue-worker.ts` keeps Prisma external, so it loads the
    engine from the artifact. The reference shim starts and stops it.
  - `NEXT_PUBLIC_*` keys in the project's plain config are passed to
    `npm run build`. They are inlined into the client bundle and ship to
    every browser: never put a secret there.
  - The builder refuses a build whose Prisma engines do not include
    `linux-musl-openssl-3.0.x`, the guest's platform. Such a build used to
    fail at runtime on the first query. Fix: install `openssl` on the build
    machine, or add the target to `binaryTargets`.
- **A new VM's network interface is no longer pruned (B-5173):**
  - The tap cleanup counts VMs that are still starting as owners, and
    deletes a tap only after it has been unowned on two consecutive passes.
    One pass could delete a starting VM's tap, which then booted with no
    network.
  - A failed drive or NIC setup now stops the start (`:vm_config_failed`)
    instead of booting a broken VM.
  - A missing bridge or tap step returns a named error instead of crashing.
- **VM serial logs (B-5174):** fusebox now uses Firecracker's
  `serial_out_path`, so each VM's serial console is written to its log (it was not before).
- **Release unpacking hardened (B-5171):**
  - Long-name and pax header data is capped at 1 MiB.
  - Malformed pax records return `:bad_header`.
  - A corrupt gzip stream returns `:bad_gzip`.
- **Laravel behind TLS termination (B-5175):** a new reference
  `shim-examples/laravel-nginx.conf` sets `fastcgi_param HTTPS on` and takes
  the client IP from the proxy networks, so Laravel builds `https` URLs
  without `TRUSTED_PROXIES`.

## v1.1.28

No migration. Optional: `victorialogs_delete_enable` (see below).

- **Secrets never reach a crash report (B-5166):** a crashed process prints
  its state, last message, exit reason and, in a supervisor report, its start
  arguments. Elixir keeps that raw report next to its text, and both log
  handlers shipped `inspect(report)`, so a fusebox VM process that failed to
  start shipped its project's secret bundle to the log store.
  - Fusebox and the control plane now install a redaction filter as the first
    `:logger` primary filter. It strips sensitive keys (`bundle_map`,
    `env_content`, `boot_token`, `token`, `password`, `ciphers`, ...) and, in
    the control plane, any key named like a secret env var.
  - The VictoriaLogs handlers ship the translated text, not the raw report.
  - `VM.Instance` drops the bundle from its state once it is in the rootfs.
- **Delete log entries that should never have been shipped:** set
  `victorialogs_delete_enable: true` and apply `refresh-victorialogs.yml`.
  Each host's store gets the delete API, protected by a key the role creates
  on the host. The insert frontend never gets it. Then run
  `playbooks/victorialogs-delete.yml` with a `_time:`-bounded LogsQL filter:
  - a dry run by default, which prints only counts;
  - `-e vl_delete_confirm=true` deletes the matches, refuses more than
    `vl_delete_max` (100) per host, and checks that nothing matches after.
- **Non-BEAM projects get no cluster overlay (B-5167):** only Phoenix/OTP
  projects, or projects with `use_cluster_ip`, get a VXLAN bridge and
  cluster IP. Other stacks, such as Laravel, Next.js and Flask, start with
  neither. In Ansible mode a bridge the inventory never created stopped
  their VMs (`link-master ... Device does not exist`). Provisioning no longer
  gives such projects a `network_id`.
- **Safe symlinks in release archives (B-5164, B-5165):**
  - The builder refuses links that leave the release tree at packaging time,
    and makes links relative to the link's own folder (`public/storage` and
    others pointed to the wrong place).
  - Fusebox unpacks releases with its own `Fusebox.SafeTar` instead of
    `:erl_tar`. It resolves link targets from the link's folder, so in-tree
    `..` links work. It refuses absolute or escaping links, paths with `..`,
    hardlinks to anything not unpacked from the archive, and devices.
  - Builder and host must be on v1.1.28 together.

## v1.1.27

No migration, nothing to set.

- **PHP version from `.tool-versions` (B-5158):** PHP projects can pin
  `php 8.3` (or `8.3.36`) in `.tool-versions`. 8.2, 8.3 and 8.4 are
  available on Alpine 3.21/3.22; without a pin, builds use 8.4. The pin
  selects Alpine's `phpNN` packages for the build and the guest, and Alpine
  sets the patch level. The build agent stages PHP (and Node, for projects
  with a `package.json`) through the runtime's asdf toolchain, which now
  writes real `node` and `php` shims; the guest's `php` and `php-fpm` links
  follow the installed `phpNN`. Needs opscenter-runtime v1.1.4. See
  `docs/profiles.md`.
- **Sandboxed PHP builds load their extensions (B-5160):** the build sandbox
  binds only named `/etc` paths, so PHP found no `/etc/phpNN/conf.d` and ran
  without extensions (Composer: "phar extension is missing"). The sandbox now
  binds `/etc/php82` to `/etc/php85` read-only; the rest of `/etc` stays
  hidden.

## v1.1.26

No migration, nothing to set.

- **Laravel builds find `php` (B-5157):** Alpine 3.21's `php84`
  package installs only `php84`; the `php` command comes from `php83`. The
  build agent's toolchain failed at `php composer-setup.php` (`:enoent`).
  The builder now links `/usr/local/bin/php` to `php84`, and fusebox links
  `usr/bin/php -> php84` inside the guest image, so `php artisan ...` works
  in Laravel guests. An existing `php` is never replaced.
- **No more binding-migration errors at control-plane start (B-11):** on
  every release start, `bin/migrate` tried to move the control plane's own
  sensitive bindings (signing secrets, `CLOAK_KEYS`, `DB_PASSWORD`,
  `GITHUB_WEBHOOK_SECRET` and others) to bundle delivery. The control plane
  issues bundles rather than fetching one, so each update was rolled back
  and logged as a long error, 8 per start. It now leaves the issuer's own
  bindings alone; the release step and
  `mix opscenter.migrate_bindings_to_bundle` share one candidate rule, and a
  real failure logs one short line.

## v1.1.25

No migration, nothing to set.

- **Non-Elixir builds use their own pipeline again (B-5153):** the build
  agent's tracker dropped the claimed build's `stack` and `config`, so every
  Laravel, Next.js, Flask, plain PHP and static build fell back to the
  Phoenix pipeline and failed at `mix deps.get` ("Could not find a
  Mix.Project"). Both are now kept. Elixir builds are unaffected.
- **Settings → Notifications** names both places the default webhook can
  live: the `DISCORD_WEBHOOK_URL` env var or the encrypted secret
  `discord` / `DISCORD_WEBHOOK_OPS`.

## v1.1.24

No migration, nothing to set.

- **Slack incoming webhooks (B-9):** a notification webhook URL on
  `hooks.slack.com` now gets every notification in Slack's format (text
  plus one attachment per message: colour, title, fields, footer, time;
  the page-tier `@ops` mention becomes `<!here>`). Discord URLs get the
  same messages as before. The fleet default and each project webhook can
  each be either kind, in the existing settings. One private Slack app with
  only "Incoming Webhooks" enabled is enough, one URL per channel. Log lines
  name the kind of webhook, never its URL.
- **Settings → Notifications** now shows the fleet default as configured
  when it is stored in the encrypted secret store (it only checked the
  config before and said NOT SET), and names its kind.

## v1.1.23

No migration, nothing to set.

- **A failed migration stops the start (B-5146):** in Phoenix/OTP releases,
  a failing `bin/migrate` used to be logged and the app started anyway. The
  new version went live and counted as healthy on an unmigrated schema.
  Now both restart scripts (BEAM and the guest shim) stop before the daemon.
  The host agent reports `{:migrate_failed, tail}` with the end of the
  migration transcript, and a swap fails like any failed start: the new
  version does not go live, and the old VM keeps serving. The transcript
  still reaches the logs (`source:migrate`). Releases without `bin/migrate`
  are unaffected.

  Check before rolling out: a project whose migration already fails today
  was being started anyway. After this release its next version will not go
  live until the migration is fixed. `SchemaMigrationsLagging` lists such
  projects.

## v1.1.22

No migration, nothing to set.

- **One SSH key handling (B-5143):** a private key pasted through a
  single-line form field or with CRLF line endings is now repaired wherever
  it is used, not only by the build agent: OpsCenter's `latest` tag listing
  (B-5140, which failed with `Load key: error in libcrypto` on such a key),
  its SSH certificate signer, and on save, so the stored secret is clean
  too. The logic lives in opscenter-runtime 1.1.3
  (`OpsCenter.Runtime.SshKey`), which OpsCenter, the build agent and the
  host agent now pin. A key that is already stored broken works as it is.
- **The source tag in package artifacts (B-7):** the build agent writes the
  nearest tag reachable from the built commit (`git describe --tags
  --abbrev=0`, without a leading `v`) to `.opscenter/version` in every
  non-BEAM artifact. An app's start script can read it, e.g.
  `APP_VERSION=$(cat /opt/app/.opscenter/version)`. No tag, or a tag name
  outside `[0-9A-Za-z._+-]{1,64}`: no file.

## v1.1.21

No migration. Builder and host agent carry only the version change.

- **The unbound role survives `--check` on a host without unbound (B-5131):**
  a dry run on a fresh host no longer fails with "Could not find the
  requested service unbound"; it says what a real run would do.
- **Release channel checks every 10 minutes (B-5134):** new tags were looked
  for at most once an hour. New admin MCP tool `check_release_channel` looks
  at once and reports what it found. No migration, nothing to set.
- **Projects can follow `latest` (B-5140):** a project whose branch is
  `latest` follows the newest release tag, release candidates included. A
  newer tag builds automatically and goes live after a person approves the
  `apply_tag` proposal on /approvals. Tags are listed with `git ls-remote`
  over the project's deploy key, so the control-plane VM now installs `git`
  and `openssh-client`. See playbook 07, step 6. No migration.

## v1.1.20

- **Declare the fleet in `FLEET_SEED_JSON` (B-2):** set it on the `ops_center`
  project's plaintext config, as described in `docs/infrastructure.md`,
  "Declaring the fleet". Each deploy's migrate step merges each server's
  `class` and `capabilities` into existing rows; it never creates rows.
  Without it, hand-registered servers keep empty metadata, and
  `cluster_status` reports no majority on a healthy cluster. An invalid value
  is refused when saved, and fails the boot with the reason. No migration.

- **`provision_project` no longer uses root SSH by default (B-1):**
  - New setting `DATABASE_PROVISIONING`, default `ansible`: the Postgres
    database is declared in `postgres.yml` and created by
    `create-databases.yml`. `provision_project` checks that the role, the
    database and the `db_password` secret exist, and otherwise refuses with
    the steps, before generating anything. It no longer generates
    `DB_PASSWORD` in this mode.
  - Projects on stacks without Postgres no longer stop at the SSH step.
  - The reason for a refused or failed provisioning is kept in the new
    `provisioning_error` field (`get_project_by_slug`). One migration adds it.
  - Set `DATABASE_PROVISIONING=ssh` only on a legacy single host that allows
    root SSH from the control plane.

- **Change VM resources over MCP (B-5130):** `set_project_resources` lets an
  admin key change a project's `cpu_units`, `memory_mb` and `disk_size_mb`
  (bounded; disk grow-only). Before, only the project settings form could.
  No migration, no config.

- **Build agent (ops-center-builder):**
  - **Deploy keys and ssh config are written 0600 from the first byte
    (B-5127).** Before, they briefly had umask permissions.
  - **A per-project GitHub token as a clone stopgap (B-4).**
    `GITHUB_TOKEN_<SLUG>` (slug upper-cased, `-` → `_`) is a bundle binding
    on **build_agent**, delivered like `DEPLOY_KEY_<SLUG>`. It lets the
    project's own clone and fetch go over https while the deploy key can't be
    added yet. The token goes in a header scoped to exactly that repo URL,
    passed through git's environment: never on disk, never on a command line,
    never to another repo. A deploy key wins when both exist. Use a
    fine-grained, read-only, short-lived token, and remove the binding once
    the deploy key is in.

## v1.1.19

- **Guest resolver and internal names (B-5119):**
  - New Ansible role `unbound`, applied by `site.yml` to `firecracker_hosts`
    (`--tags unbound`) and at new-host bringup. unbound replaces
    systemd-resolved's stub listener on the bridge gateway; guests keep the
    same nameserver address and need no change. The role removes
    `/etc/systemd/resolved.conf.d/vm-dns.conf` and the
    `fc-bridge-resolved-rebind` unit (the nftables role no longer installs
    them) and restarts systemd-resolved once: guests see a few seconds
    without DNS.
  - Optional inventory: `unbound_forwarders` (default: recurse from the
    roots), `unbound_internal_hosts` (fixed `.internal` names).
  - With the matching host agent release, `<project>.internal` resolves to
    the project's running VMs (use it as an add-on's base URL).
  - New log-analysis rule `nxdomain_spike` (DNS failures concentrated on one
    host) with runbook `nxdomain-spike.md`; `unbound.service` is declared as
    a managed host service, so a stopped resolver alerts.
  - The fusebox role writes two new keys into the helper config
    (`/etc/fusebox-priv.json`): `dns_subnets` (every Firecracker host's
    `fc_bridge_subnet`) and `unbound_control_socket`.
  - Order: run `site.yml --tags unbound` and the fusebox role, then roll out
    the host agent. Until then the host agent finds no control socket and
    does nothing.
- **First build of a private project on a fresh build VM (B-5125,
  ops-center-builder):** the deploy key, its ssh alias and the pinned host
  keys were set up only after the clone URL was chosen, so the very first
  build cloned the bare github.com URL and failed with `Host key
  verification failed` (the retry then worked). They are now prepared first.

## v1.1.18

- **Laravel apps (first tenant onboarding):**
  - **Logs reach VictoriaLogs.** The laravel profile now sets
    `LOG_CHANNEL=opscenter` (was `syslog`, Laravel's *local* syslog, which
    the guest does not run, so every line was lost). The channel comes from
    the PHP runtime `ops-center/runtime` >= 1.1.1: UDP syslog to
    `SYSLOG_HOST`. **Action:** a Laravel app needs that runtime (or its own
    `opscenter` channel); without it Laravel falls back to
    `storage/logs/laravel.log` inside the VM.
  - **The PHP runtime is installable**, from its own repository
    `kittyfromouterspace/opscenter-runtime-php` (Composer `vcs` repository,
    signed tags; see `profiles.md`). `composer require` from Packagist never
    worked.
  - **Guest PHP extensions match the build** (ops-center-builder): the
    guest gets the extensions `composer.lock` asks for (package and root
    requirements) and the ones Laravel itself needs (ctype, tokenizer,
    session, dom, fileinfo, pdo, pcntl, posix, …). Before, an app could
    build and then fail to boot.
  - **A failed `bin/migrate` stops the start** (ops-center-host, non-BEAM
    stacks), like a failed `bin/prestart`; the log tail is in the swap
    error. Before, the new release started against an unmigrated schema.
    Phoenix/OTP projects are unchanged.
  - **Reference shim rewritten**
    (`infrastructure/firecracker_image/files/shim-examples/laravel*.sh`):
    separate `bin/prestart` and `bin/migrate` files (the host calls those,
    never `bin/<app> prestart|migrate`), processes started under
    `opscenter-runtime-exec` so bundle secrets reach fpm and workers, fpm
    with the project's `php-fpm.conf` (`clear_env = no`), heartbeat and
    metrics processes, and no `config:cache` (it wrote every secret to
    disk and missed bundle secrets).
- **Dry runs (`--check`) of the `victorialogs` role** no longer fail: on a
  host without rsyslog yet, and on every host because the version check was
  skipped and the role then "downloaded" a tarball.
- **`release_ref` in dry runs:** the lookup runs in `--check` too (it used
  to see "no answer" and stop), and every run now prints which release it
  uses ("Platform release for this run: …").
- **Multi-line secrets (B-5116):** the secret value field in Settings →
  Secrets is now a masked multi-line field, so a pasted SSH deploy key or TLS
  key keeps its line breaks. Before, they were stripped and builds failed to
  clone with `error in libcrypto`. A key that has lost its line breaks is now
  refused with a message. The build agent repairs keys stored before this
  release, so they don't need to be entered again.

## v1.1.17

- **Ansible takes the platform release from the installation:**
  - New `GET /api/v1/release` (fleet operators): the release the channel last finished rolling out.
  - New role `release_ref` runs first in every role and play that reads `ops_center_release_ref`.
    It asks that endpoint, compares the answer with an optional pin and sets the ref for the run.
    A pin older than the rolled-out release stops the run (`-e ops_center_allow_downgrade=true`
    overrides). If OpsCenter is configured but does not answer, the run stops too
    (`-e ops_center_release_offline=true` falls back to the pin).
  - **To use it:** put a fleet operator's API key into the Ansible vault as
    `vault_ops_center_release_api_token` and make sure `ops_center_url` is set. Then drop the pin, or
    rename it to `ops_center_release_pin` and keep it only for a first install.
    Until then nothing changes: without a key, the role uses the pin as before.
- **Logs readable on every install (B-5113):** ops center reads logs only
  through the store's authenticated listener (`:9429`) with
  `VICTORIALOGS_SELECT_PASSWORD`, and nothing gave it that password. Without
  it every log read failed with "select disabled".
  - The `victorialogs` role now hands the vault's
    `vault_victorialogs_select_password` to ops center
    (`POST /api/internal/victorialogs/select-password`, shared internal
    token). ops center checks it against the store, stores it encrypted as
    `ops_center/victorialogs_select_password` and binds it.
  - **Existing installs:** after upgrading, run
    `ansible-playbook playbooks/site.yml -t victorialogs`. If the password was
    missing or different, the control plane restarts once, one node at a time.
  - The play needs `ops_center_url` and `vault_internal_api_token`, which the
    `host_admins` role already uses.
  - `ops-center.env.j2` writes the password and points `VICTORIALOGS_URL` at
    the bridge address, for a control plane started by Ansible before
    adoption. `prepare_control_plane/1` imports it.
  - Log tools now say `LOGS UNREADABLE` with the cause instead of blaming the
    query. New alert `LogsUnreadable` (runbook `logs-unreadable.md`).
- **MySQL and MariaDB databases appear on Databases and /drift (#46):** the
  database monitor crashed on MySQL's fractional sizes (`Decimal.to_integer`)
  and was discarded every minute once a MySQL database held data. Sizes are
  now rounded.
- **Pending updates are shown (B-5112):** a project with an update on its
  way reads `UPDATING` instead of green, with the reason. Reasons:
  - an open release: awaiting approval, waiting for an earlier platform step,
    or rolling out;
  - a newer GitHub head (not for a version-pinned intent);
  - a reconciler hold that lifts by itself, with its end time where the
    reconciler's rule gives one ("rate-limited until 16:36 UTC").

  Drift with such a reason also reads `UPDATING`; drift without one stays
  `DRIFT`. The sidebar, the Missions page, the project page and Mission
  Control (a release line) show it. `/api/v1/mission-control` adds `pending`
  to each project summary and `updating` to the pill values; MCP
  `deployment_status` adds `pending` to each row. No migrations.

## v1.1.16

- **Runtime certificates, second half (ops-center-host#19):** the host agent's sudo probe now checks the email and port it actually issues with. Before, it probed the placeholders, so on installs with a real `haproxy_acme_email` it failed with `{:sudo_denied, ""}` even after v1.1.14 passed the right email. No action needed beyond the v1.1.14 step (`ACME_EMAIL` on `ops_center`). Re-enqueue domains whose certificate failed.

## v1.1.15

- **Add a project over MCP (B-5108):** `add_project`, `provision_project`
  (only inside a break-glass window) and `build_project`. They are admin only.
  See playbook 07, phase 5.
- **`ProvisionWorker` secrets are now encrypted (B-5108, repairs B-1448):**
  - Before, it stored the generated app secrets unencrypted in
    `encrypted_value`, and those rows cannot be decrypted.
  - A project provisioned that way now fails provisioning with
    `{:undecryptable_secret, key}`. Set the secret again under Secrets, which
    encrypts it, then re-run.
  - A re-run keeps existing secrets instead of rotating them.

## v1.1.14

- **Runtime certificates use the installation's ACME email.** Before, a domain added at runtime failed with `{:sudo_denied, ""}` on every install that set `haproxy_acme_email`. The control plane passed the placeholder email, and the fusebox sudo rule pins `--email`.
  - The control plane now reads `ACME_EMAIL` and `ACME_HTTP01_PORT`.
  - `ops-center.env.j2` writes both from `haproxy_acme_email` and `haproxy_acme_http01_port`, and `Bootstrap` carries them into the `ops_center` project config.
  - The placeholder default is now `admin@example.com` everywhere.
  - **Existing installs:** set `ACME_EMAIL` on the `ops_center` project to the inventory's `haproxy_acme_email`, and `ACME_HTTP01_PORT` if it is not 8888. Then apply the config, which restarts the control plane. Re-save or re-enqueue any domain whose certificate failed.

## v1.1.13

- **Datastores per engine:**
  - `Database.engine` adds `:mysql` and `:redis`.
  - The unique index moves from `name` to `(engine, name)` (migration `datastores_engines`). Its `down` fails if two engines already hold the same name.
  - The SQL sweep reads writable hosts only and tags rows with the host's engine; rows from MySQL hosts previously labelled `mariadb` are replaced on the first sweep.
  - Redis shows one row per project ACL user.
- **SQL DDL goes to writable hosts only:**
  - `MariaDBAdmin.writable_hosts/0` lists hosts that are not replicating and have `read_only` off.
  - A project placed on a replica host now gets its database on the primary.
  - With no writable host, provisioning returns `{:error, :no_writable_sql_host}`.
- **MySQL replicas are read-only:**
  - The role persists `super_read_only=ON`; `configure_replica` sets it too, and `promote_replica` lifts it persistently.
  - After a failover, name the new primary in the inventory before the next `site.yml -t mariadb` run, or the role makes it read-only again.
- **Step-up TOTP for sensitive actions (B-5106). Read before upgrading:**
  - Changing secrets or bindings, creating, approving or rejecting users, changing roles, revoking fleet keys, disconnecting GitHub, changing add-ons and creating a personal API key now need a TOTP code confirmed in the last 10 minutes (`:step_up_window_s`).
  - **Users without TOTP cannot do these actions at all until they enable TOTP under Security.** Make sure at least one admin has TOTP set up before you upgrade.
  - Signing in counts as a confirmation. After 10 minutes the user is asked for a fresh code and sent back to the page.
- **Migration `b5092_oauth_client_skip_consent`** (additive): `oauth_clients.skip_consent`, default false. Static clients in `OPSCENTER_OAUTH_STATIC_CLIENTS` take `"skip_consent": true`, and so does `mix ops_center.oauth.register_client --skip-consent`. Only first-party add-ons mounted on ops center's origin should use it (B-5092, see `addons.md`).
- **`GET /nav`** (B-5063): the signed-in user's sidebar as JSON, for add-on pages served under ops center's origin. Core's own sidebar is now built from the same data.
- **Add-on mounts:** the edge refuses (502) a mounted add-on's response that sets ops center's session cookie (B-5064). Re-render the edge (`site.yml -t haproxy`) to apply it. Before turning on `ADDON_EDGE_MOUNTS`, read `addon-mounts-security.md`.

## v1.1.12

- MySQL 8.4 host service (B-5086): set `mariadb_engine: mysql` before the first
  `site.yml -t mariadb` run and add `"engine": "mysql"` to each host in
  `MARIADB_HOSTS_JSON`. An existing MariaDB fleet changes nothing.
- `roles/mariadb` now derives `mariadb_role` and `mariadb_server_id` from the
  compute group order when host_vars do not set them. Before, every host
  defaulted to primary with server id 1.
- Platform (system) projects no longer take a ready build automatically
  (B-4874): their version moves only by repin or the release channel.

## v1.1.11

Redis users are now enforced (B-5085). Until now, any guest could read every project's Redis keys without a password.

Do the steps in this order. Redis's open `default` user stays on until the last one.

1. **Deploy the release.**
2. **Point `REDIS_HOSTS_JSON`** at each host's direct container port (6380), not the `:6379` frontend.
3. **Add two vault values.** Both letters and digits only.
   - `vault_redis_admin_password`
   - `vault_redis_replication_password`
4. **Run `site.yml -t redis -e redis_acl_enforce=false`.**
   - It writes `redis.conf` with an `aclfile` and restarts Redis once.
   - It creates `opscenter-admin` and `opscenter-repl`.
   - `default` stays open.
5. **Bind `REDIS_ADMIN_PASSWORD`** on the platform project, with the same value as `vault_redis_admin_password`.
   - Admin calls now log in as `opscenter-admin`.
   - If the binding comes before step 4, every admin call fails with `WRONGPASS`.
6. **Re-provision every project that uses Redis.**
   - Affected stacks: laravel, php_plain, nextjs and flask.
   - Each project gets `REDIS_USERNAME`, and a user saved on both hosts.
   - Redeploy it so the guest picks up the new env.
7. **Run `site.yml -t redis`** without the flag. This turns `default` off.

**Rotating the admin password:** the script logs in with the vault's admin password. Change the password in Redis first (`ACL SETUSER opscenter-admin resetpass >NEW` as the current admin), then update the vault and the binding.

## v1.1.9

- Host agent: the smoke test before a self-update no longer inherits the
  running release's environment. Up to 1.1.8 an agent refused every release
  with a different version number (`release_smoke_failed`, "releases/1.1.6/
  env.sh: No such file"). Agents that have the bug can't install the fix
  themselves: pause the fusebox project and install 1.1.9 on each host with
  the reworked `playbooks/deploy-fusebox.yml`, which installs a pipeline build
  by hash (see "If the agents refuse every new release" in
  `infrastructure/runbooks/host-agent-adoption.md`). Then re-pin and resume.
- `deploy-fusebox.yml` no longer takes `/tmp/fusebox-release.tar.gz` and no
  longer rewrites `/etc/fusebox/env` (the role owns it).

## v1.1.8

- No code change. v1.1.7 of the host agent and the builder was tagged without
  a version bump and reports itself as 1.1.6. Pin v1.1.8 instead of v1.1.7.

## v1.1.7

- Control-plane adoption: `Bootstrap.prepare_control_plane/1` moves the
  settings of an Ansible-started control plane into OpsCenter (secrets into the
  secret store, read on the server; domain, overlay network, hosts and cookie
  into the project row), and `Bootstrap.adopt_control_plane/1` hands it to the
  reconciler. The first takeover must be a version change. Read
  `infrastructure/runbooks/control-plane-adoption.md` first, and upgrade the
  host agents to 1.1.7 before adopting.
- Host agent: a start keeps the env file it replaces, and stopping a
  rolled-back version restores it while the previous VM still runs. Before,
  the file kept naming the failed version (the control-plane watchdog booted
  it after a reboot, and the heartbeat reported the old VM with the new
  config hash).
- Also in this release: the fusebox role checks the source of the
  root-run files it copies against the release pin (`fusebox_source_ref`), and
  has a `fusebox_dirs` tag for the directory layout alone.

## v1.1.6

- Host agent adoption: `OpsCenter.Release.Bootstrap.adopt_host_agent/1` hands
  the host agents to the reconciler at a release the install's builder made.
  Read `infrastructure/runbooks/host-agent-adoption.md` first.
- The builder links against musl. Hosts running a pipeline-built host agent
  need `fusebox_release_libc: musl` and
  `playbooks/apply-fusebox-role.yml --tags musl_runtime`, which now takes the
  libraries from the builder's base image, refreshes them and verifies them.
- `apply-fusebox-role.yml` no longer loads the role defaults as play vars:
  inventory values for fusebox role variables now take effect. Check your
  inventory for stale ones before the next full run.
- Host agents smoke-test every bare-metal release before swapping it in, and
  leave `/opt/fusebox-staging` (owned by the role) in place.
- New `playbooks/verify-ops-center-env.yml`: fails listing the key names where
  the control-plane env file differs from the template. Run it after
  `sync-ops-center-env.yml`.

## v1.1.5

- Builder: two more sandbox fixes. Git dependencies are fetched from the
  shared mirrors (git ignored the environment-only `safe.directory` and reported
  "dubious ownership"), and `/tmp` is writable for the build user (asset builds
  failed with ERR_DLOPEN_FAILED). Replace the builder as for 1.1.3.
- `bootstrap-builder.yml` and `register-platform.yml` no longer fail at random
  while looking up the control-plane VM.
- After upgrading, run `register-platform.yml -e register_platform_repoint=true`
  so the platform projects follow the new release tag.

## v1.1.4

- Builder: builds find the shared Erlang/Elixir installs inside the sandbox
  (`ASDF_DATA_DIR`). With 1.1.3 every build stopped at `mix deps.get` with
  "unknown command: mix". Replace the builder as for 1.1.3.
- The host agent's project page lists the agent on each server: connected,
  version, uptime, and whether the version is the pinned release.

## v1.1.3

- Builder: the build sandbox creates its mount-point directories readable for
  the build user. Builder 1.1.2 and earlier, under the agent's 077 umask, made
  `/etc` and `/root` owner-only inside the sandbox, and every build failed right
  after the toolchain step ("Error loading shared library ...: Permission
  denied"). Replace a builder that cannot build with
  `bootstrap-builder.yml -e builder_replace=true`.

## v1.1.2

- One migration: `projects.system`.
- OpsCenter, the builder and the host agent are now *system projects*: admins
  see them in their own section, nobody else does, and they cannot be deleted.
  Run `playbooks/register-platform.yml` once after the upgrade. It creates the
  missing ones paused. Existing ones keep their repo, branch and settings.
- Resuming the `ops_center` project is refused until its own settings
  (database URL, encryption keys and the rest) are bound to it. Before, resuming
  it on a fresh install restarted the control plane with a config it could not
  boot with.
- `RECONCILER_MODE=authoritative` on every control-plane host. Only the elected
  leader acts, but earlier templates set every host except the first to
  `shadow`, so nothing was deployed while another host led, and no alert was
  raised. Check `/etc/firecracker/ops_center.env` on each host and restart the
  control-plane VMs one at a time after changing it.
- No builder yet? Run `playbooks/bootstrap-builder.yml` (runbook `build-agent.md`).
  It verifies the signed tag and builds the first builder on the build host.
- Builder 1.1.2 uses the direct control-plane address only if it answers.
  Earlier builders on hosts that isolate VMs from each other timed out on every
  job request.

## Later releases

New schema changes ship as ordinary migrations after the baseline; never edit
the baseline itself.

The Recollect tables are at upstream Recollect migration `20261109400000`.
Generate the next Recollect upgrade with
`mix recollect.gen.upgrade --from 20261109400000`.
