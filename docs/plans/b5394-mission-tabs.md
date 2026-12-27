# B-5394: mission page, 15 tabs to 5, one Settings

Status: **approved 2026-12-26.** The owner accepted all four recommendations:
the Overview Work block shows counts with links; environment variables are
edited in place in Settings; the go-live and add-test forms stay a sub-page;
the header keeps only the environment badge, status and Pause/Resume.

Sequencing: step (a), the whole-file split, waits until B-5396 (which edits
`mission_live.ex`) is on main. The failing tests for the five tabs and the
old `?tab=` redirects come first.

Part of the UI review family (ui-review-2026-12). The owner asked for this
consolidation (one Settings, no Config/Settings split). Words follow the
B-5402 glossary; components come from B-5403. See "Order across the five"
at the end.

## What the page is today

`/missions/:slug` (`mission_live.ex`, 4657 lines) has 15 tabs:

| Tab today | What it shows |
|---|---|
| PROGRESS (`:overview`, default) | **Work** progress, not deploy progress: families under way, campaigns in flight, open tickets, recently closed, soaking, SOC insights |
| SNAPSHOT | the old overview: mission profile, desired state (ProjectIntent), current build (BuildArtifact), replicas, recent activity, app telemetry (BEAM, cluster, health checks, release) |
| VERSIONS | builds, deploy/pin, dependency snapshot |
| REPLICAS | replica rows, host agents |
| CONFIG | read-only: desired config hash, per-replica config hash, bindings list ("Edit via Crypto Keys (admin)") |
| DATABASE | identity, capacity, last backup; anonymise result |
| DOMAINS | routing (primary, aliases), reachability (port, health path, VM IP), backend pool |
| CRONS, PROCESSES | LiveComponents |
| TRAFFIC, METRICS, LOGS | edge traffic, app metrics, log stream (5 s refresh) |
| ACTIVITY | event log |
| PIPELINE | active build, build queue, deploy pipeline, runtime errors; anonymise panel (test env) |
| SETTINGS | provisioning alert, compute and deployment cards, EDIT CONFIG form (name, memory, disk, CPU, target servers, port, health path, strategy, playbook, release name/module, primary domain, webhook, mission group, additional domains), operators, decommission; Source form (admins) |

Domains are edited in the SETTINGS form, shown on DOMAINS, and again on the
separate `/missions/:slug/environments` page. Header text names an MCP
tool ("Mark a real site live with set_project_environment").

## Proposed tabs

Five tabs, URL-addressable (`?tab=`), each with stacked sections and a small
in-page section list (`?tab=deploy&section=pipeline` scrolls to it).

### 1. Overview (default, `?tab=overview`)

"Is this mission healthy and what is it running?"

- **Status**: desired version vs running version per replica, health,
  reconciler state (paused or not), drift count. Replaces the header badge
  cluster, which keeps only the environment badge, the status pill and
  Pause/Resume.
- **Current build**: hash, source ref, built and deployed times, size.
- **Recent activity**: last 5 events, link "All activity" to Deploy ›
  Activity.
- **App health**: compact health checks and release line; BEAM and cluster
  details behind "More" (they are diagnostics).
- **Work**: counts only (open, soaking, awaiting deploy, situations) with
  links to `/backlog?project=<slug>`, to the mission's campaigns and to the
  situations. The full family, campaign and ticket lists from today's
  PROGRESS move to the Backlog page filtered by mission (**Decision 1**).
- Not-provisioned notice, when it applies, links to Settings › Compute &
  deploy.

### 2. Deploy (`?tab=deploy`)

Sections: **Versions** (builds, deploy and pin), **Pipeline** (active build,
queue, deploy steps, runtime errors), **Replicas** (replica rows, host
agents), **Activity** (full event log).

### 3. Runtime (`?tab=runtime`)

Sections: **Processes**, **Crons** (both stay LiveComponents),
**Database** (identity, capacity, last backup, anonymise result),
**Domains** (read view: routing, reachability, backend pool; "Edit in
Settings" link).

### 4. Observe (`?tab=observe`)

Sections: **Traffic**, **Metrics**, **Logs**. The log stream's 5 s refresh
runs only while Observe is open, as today for LOGS.

### 5. Settings (`?tab=settings`)

The only place anything about the mission is edited. Each section saves on
its own (one form per section instead of one EDIT CONFIG form).

| Section | Fields / content | From |
|---|---|---|
| General | name, mission group, notification webhook | EDIT CONFIG |
| Compute & deploy | memory, disk, CPU units, servers, port, health path, deploy strategy, playbook, release name, release module; provision button when not provisioned | EDIT CONFIG, compute/deployment cards, provisioning alert |
| Source | repo and branch, review and two-factor confirm (admins) | Source panel |
| Environment variables | the mission's variables (name, source secret, description), config hash and whether every replica has applied it; add/edit/remove | CONFIG tab + the mission's part of Secrets › bindings |
| Domains | primary domain, additional domains | EDIT CONFIG (the DOMAINS tab becomes read-only) |
| Environments | test/live pair, readiness checklist, refresh test from live, promote, go live / add test environment | `/missions/:slug/environments` |
| Team | members and their roles | Operators section |
| Danger zone | decommission (typed-name confirm) | decommission button |

**Decision 2, environment variables**: edit them here, in place (same Ash
actions and admin check as the Secrets page; the Secrets page keeps the
fleet-wide list), or show them here with a deep link to Secrets filtered by
mission. Recommendation: **edit in place**, because "one place to edit each
thing" is the point; the Secrets page then lists variables per mission
read-only with links back.

**Decision 3, Environments**: the readiness checklist, refresh and promote
move inline. The go-live and add-test forms stay on
`/missions/:slug/environments` as a sub-page (breadcrumb: Missions › name ›
Settings › Environments), reached only from this section. Recommendation:
yes; folding the multi-step forms into a tab section makes the tab long.

## Old tab values

`?tab=` values from links and bookmarks keep working:

| Old | New |
|---|---|
| overview (PROGRESS), snapshot | overview |
| versions, replicas, pipeline, activity | deploy, section of the same name |
| config | settings, section environment-variables |
| database, domains, crons, processes | runtime, section of the same name |
| traffic, metrics, logs | observe, section of the same name |
| settings | settings |
| unknown | overview |

The mapping is a `push_patch` in `handle_params` so the URL shows the new
value. In-repo links (`traffic_components.ex` `?tab=traffic`,
`EnvironmentSwitch.side_path/2`) are updated to the new values.

## Text

Developer text goes (B-5402 rules). Examples:

| Today | Proposed |
|---|---|
| tab label "CONFIG" | gone |
| "PROJECTINTENT.REPLICA_SERVERS IS EMPTY" | "No servers are assigned to run this mission." |
| "Sourced from `OpsCenter.Domain.Database` (refreshed by the `DatabaseMonitor` Oban job every minute)" | "Updated every minute." |
| "Mark a real site live with set_project_environment" | "Test environment. To make it live, use Settings › Environments › Go live." |
| "NOT PROVISIONED // Target servers not configured" next to "REPLICAS server1" | one consistent state: the notice shows only when the mission really has no servers, and says what to do |

Each section's empty state says what to do next (B-5403 `empty_state`
action slot).

## Code split

AGENTS.md prefers function components over LiveComponents. Plan:

```
lib/ops_center_web/live/mission_live.ex            mount, handle_params, events, loaders (target < 1500 lines)
lib/ops_center_web/live/mission_live/overview_tab.ex
lib/ops_center_web/live/mission_live/deploy_tab.ex
lib/ops_center_web/live/mission_live/runtime_tab.ex
lib/ops_center_web/live/mission_live/observe_tab.ex
lib/ops_center_web/live/mission_live/settings_tab.ex
lib/ops_center_web/live/mission_live/crons_component.ex       (unchanged)
lib/ops_center_web/live/mission_live/processes_component.ex   (unchanged)
```

Each tab module holds its function components and their private helpers.
Events stay in `MissionLive`. Tab loads are per section (today's
`maybe_load_tab/2` clauses become per-section loaders started together when
the tab opens, so opening Deploy loads versions, pipeline, replicas and
activity in parallel).

Done in two steps so review stays readable: (a) move code into the tab
modules with no behaviour change (tests stay green), (b) regroup the tabs,
change the text, and add the settings sections.

## Tests first

- Tab list is exactly Overview, Deploy, Runtime, Observe, Settings; no tab
  named Config.
- Every old `?tab=` value patches to its new tab and section (table above).
- **One place to edit**: every `config[...]` / settings form field renders
  only under Settings; Runtime › Domains has no inputs.
- Each section's empty state text, for a mission with no replicas, no
  database, no domains.
- Environment variables: an admin adds and removes one in Settings; a
  non-admin sees them read-only (follows B-5398's gating helper).
- Existing mission LiveView tests are moved, not deleted.

## Decisions for the owner

1. Overview's Work block: counts with links to Backlog/Campaigns
   (recommended), or keep the full PROGRESS lists on Overview.
2. Environment variables edited in place (recommended) or deep link to
   Secrets.
3. Go-live / add-test forms stay a sub-page (recommended) or fold into the
   tab.
4. Header: keep only environment badge, status and Pause/Resume
   (recommended); the desired-version hash moves to Overview › Status.

## Order across the five

1. B-5402 glossary (words).
2. B-5403 step 1 (components: table, button, field, time, badge,
   empty_state).
3. B-5397 navigation (breadcrumbs; campaigns reached from here). The
   `?project=` filter on `/backlog` that Overview › Work links to is added
   by this plan.
4. **This plan**: step (a) can start any time; step (b) after the above.
5. B-5404 Mission Control and Drift.
6. B-5402 sweep.

Other sessions: B-5396 (broken controls) and B-5399 (validation) may touch
the settings form; whichever lands second rebases. B-5398 owns the
permission checks used for Settings sections.
