# B-64: environments × logs

## Problem

A product can run as a test project and a live project (B-5260:
`Project.environment` is `:test`, `:live` or nil; a live project names its
test project in `environment_of`). Their logs do not know that:

- no log record says which environment it came from, or that two projects
  are one product;
- `get_logs` / `get_vm_logs` take a project slug only;
- the mission page's TEST | LIVE switch opens the other project's page on
  its overview tab, and the LOGS tab matches `service:<slug> OR
  app_name:<slug>` (unquoted, and without the B-61 VM-hostname check);
- alert routing ignores the environment: an error spike on a test project
  can page like one on live.

Parts 4 (retention/redaction) and 5 (slug naming) of the ticket are owner
decisions and are not built here (see the end).

## 1. The environment reaches every app

### Variables

| variable | value | set when |
|---|---|---|
| `OPS_CENTER_ENVIRONMENT` | `test` / `live` | the project is `:test`, or `:live` **and** linked to a test project |
| `OPS_CENTER_ENV_PAIR` | the live project's slug | the project is either member of a linked pair |

Rendered in `EnvBuilder.profile_core/3` next to `OPS_CENTER_STAGE`, on
every stack. Not overridable: `project.config` sits under the derived map,
and both names join `@core_keys`, so a secret binding can't shadow them
either.

**Why not reuse `OPS_CENTER_STAGE` (B-26).** It has two values and other
jobs: `production` for live *and* platform projects, `test` for test *and*
unmarked projects (the banner's "unset counts as test" rule). Logs need to
tell test from unset and live from platform. Changing its values would
change the banner contract the runtimes already ship.

**Why not set them for every project.** Unset projects get neither
variable, and neither does a live project without a test twin. Their env
map and `desired_config_hash` stay byte-identical, so they don't restart on
upgrade. An absent `environment` field reads as "none or not known here";
core answers environment questions from its own database (below), which is
the authority anyway: syslog-only senders (B-61) and apps on a runtime
older than 1.6.0 carry no field at all.
The cost: a raw LogsQL `environment:live` misses an unlinked live
project's lines. If the owner prefers the field on every live line, it is
a one-line change (emit `live` for every live project), and every live
project restarts once.

### Rollout

- A Project update already fires `SyncIntentAfterProject`, so setting an
  environment moves the hash and the normal config apply rolls the new env
  out (as B-57).
- **Linking:** `Environments.link/2` updates the test project first and the
  live one second, so the test project's hash is computed before
  `live_of/1` finds its twin. `unlink/1` updates only the live project.
  Both now re-sync the test project's intent after the transaction
  (`SyncIntent.sync_for_project/1`), so `OPS_CENTER_ENV_PAIR` arrives on
  both sides and leaves both sides.
- **Upgrade:** test projects and linked live projects re-apply once
  (their env gains the variables). Unset projects and unlinked live
  projects don't. `docs/upgrading.md` says so under "Next release".
- Known gap: deleting a linked live project leaves the test project's
  `OPS_CENTER_ENV_PAIR` stale until its next config change. Log lines then
  name a pair that no longer exists; nothing reads the field for routing.

### Shippers

opscenter-runtime 1.6.0 (`feat/b64-env-logs` there) adds `environment` and
`env_pair` to every JSON record when the variables are set (Elixir, PHP,
Node). The UDP syslog path has no structured fields; the B-61 match plus
the database resolve its environment.

## 2. UI and MCP

### `get_logs` / `get_vm_logs`: optional `environment`

`environment`: `"test" | "live" | "none"`. Resolved from the database, not
from the record field (see above):

- **With `project`** (both tools): picks that member of the project's pair
  (`Environments.pair/1`). `get_vm_logs(project: "example_app",
  environment: "test")` reads `example_app_test`'s logs. A project with no
  such side answers with a plain message ("example_app has no test
  environment"). `none` only matches a project without an environment.
- **Without `project`** (`get_logs`): the app lines of every project in
  that environment (`live` includes unlinked live projects, `none` the
  unset and platform ones), as an OR of the per-project B-61 matches.
  No project in that environment answers with a message, not a query.
- Anything else answers with the list of valid values.

`FleetStatus.project_match/1` becomes public (`project_logs_match/1`) so
the mission page uses the same match.

### Mission page

- The LOGS panel uses `FleetStatus.project_logs_match/1` (quoted slug, the
  guest-syslog VM-hostname check), so it shows the same lines as
  `get_vm_logs`.
- The TEST | LIVE switch links keep the active tab
  (`/missions/<other slug>?tab=logs`). On the LOGS tab, switching shows the
  other member's logs. Each environment keeps its own page, so "the
  selected member" is the page's project; no second query path.
- The panel heading names the environment (`LIVE`, `TEST`,
  `TEST · UNMARKED`, `PLATFORM`; `Projects.Stage.label/1`).

### Skipped: the pair signature view

"Did this error appear in test first?" would be one more MCP tool,
e.g. `log_signature_pair(project, filter, since)`: for each member of the
pair, `<member match> AND (<filter>) | stats min(_time) first, max(_time)
last, count() lines`, and a line saying which side saw it first. Cheap to
query, but a new tool means a policy entry, the tool lists, docs and tests.
Left for a follow-up ticket.

Also skipped: an environment filter on the fleet /logs page.

## 3. Alert policy per environment

### Where alerts are routed today

- **Per-alert path** (`Monitoring.upsert_finding/3`): the rule's `route/0`
  (`:page | :notify | :dashboard`) becomes `metadata["tier"]`;
  `DiscordNotifier.alert_tier/1` and `MobilePush` read it. Log rules
  (`LogAnalysis.Rule`) route `:dashboard`; a critical log finding is
  escalated through the same dispatch (`Scanner.submit_alert/2`).
- **Situation path** (`Insight.SituationNotifier`, authoritative since
  B-2621): P1 pages, P2 notifies once, P3/P4 go to the daily digest. A
  test project's error spike or outage can reach P1 through the scorer
  (critical outage floor, anomaly magnitude).

### Change

New `OpsCenter.Monitoring.EnvironmentPolicy`:

- `cap_route(route, environment)`: `:test` turns `:page` into `:notify`;
  everything else is returned unchanged.
- `max_route(environments)`: `:notify` when the list is non-empty and
  every entry is `:test`, else `:page`.
- `threshold(key, environment, default)`: the per-environment threshold
  hook. Reads `config :ops_center, OpsCenter.Monitoring.EnvironmentPolicy,
  thresholds: %{test: %{key => value}}`. Returns `default` when nothing is
  configured for that environment and key, without touching the database.
  Shipped with no thresholds, so every rule behaves as today.

Wired in:

1. `Monitoring.upsert_finding/3`: after the rule tier, cap it by the
   attributed project's environment. A capped alert stores `tier:
   "notify"`, plus `environment: "test"` and `tier_capped_from: "page"` in
   its metadata, so the board shows why it didn't page (visibility before
   action). Live, unset and unattributed alerts are unchanged, metadata
   included.
2. `SituationNotifier.run/1` gives each situation its `max_route` from its
   projects' environments; `decide/3` treats a P1 whose `max_route` is
   `:notify` as P2 (notify once, again only when it worsens). A situation
   with a live, unset or no project pages as before.
3. Threshold hooks: `LogShippingSilent` (`:log_silence_min_daily_lines`,
   default 100) and `ErrorRateSpike` (`:error_rate_min_count` 10,
   `:error_rate_spike_multiplier` 5.0), looked up per slug/service.

Test projects still show on the board and still notify; they page only
for a total outage (owner, 2026-12-25): an `all_replicas_down` alert keeps
its `:page` route, and a situation containing one
(`alert_type:all_replicas_down` in its entities) may page.

## Tests (written first)

- **EnvBuilder** (`env_builder_environment_test.exs`):
  - a test project renders `OPS_CENTER_ENVIRONMENT=test` and no pair;
  - a linked pair renders `test`/`live` and `OPS_CENTER_ENV_PAIR=<live
    slug>` on both;
  - unset and unlinked live projects: no new keys, env map and
    `ConfigHash.compute/1` equal to the values without this change;
  - `project.config` and a binding can't override either key.
- **Environments:** `link/2` moves the test project's
  `desired_config_hash`; `unlink/1` moves it back.
- **FleetStatus** (`fleet_status_logs_test.exs`):
  - `build_logs_query/1` with `environment` and no project ORs the
    environment's projects' matches; with a project, picks the pair
    member; missing side, `none` on a paired project, an empty
    environment and an unknown value answer with messages;
  - `vm_logs` with `environment` reads the other member.
- **Mission page:** the switch links carry `?tab=logs` on the LOGS tab;
  the panel heading shows the environment; the panel query is
  `project_logs_match/1`.
- **EnvironmentPolicy:** `cap_route/2`, `max_route/1`, `threshold/3`
  default and configured.
- **Monitoring dispatch:** a `:page` rule's finding on a test project
  stores tier `notify` and the cap metadata; on live and unset projects
  tier `page` and no new metadata.
- **SituationNotifier.decide/3:** test-only P1 → `{:notify, :new}`;
  test + live P1 → `{:page, :new}`; no projects → `{:page, :new}`;
  already notified → `:none`.
- **Rules:** `ErrorRateSpike` and `LogShippingSilent` use a configured test
  threshold for a test project's service and the default otherwise.

## Mutations

- Cap applied to live or unset projects.
- Cap skipped for test.
- `max_route` true for a mixed situation.
- Pair lookup returns the wrong side.
- Unlinked live project emits the variable (byte-identical test fails).
- Link without the test re-sync.

## Not in this change (owner decisions)

- **Part 4, retention and redaction:** owner 2026-12-25: the same for every
  environment for now (30 days). A later per-environment retention would
  need a VictoriaLogs-side rule keyed on the `environment` field (present
  on test and paired lines once apps run runtime 1.6.0) or a separate
  stream per environment; unlinked live and unset lines carry no field, so
  that rule would treat "no field" as the default class.
- **Part 5, slug naming:** split out as B-65.

## Release

- opscenter-runtime 1.6.0 (fields in the shippers).
- Core: the next release after v1.1.41 (env variables, log filters,
  mission page, alert policy). No migration.
- Each app gets the fields after bumping to runtime 1.6.0; core's filters
  and alert policy work without the bump (database-resolved).

Ticket: B-64
