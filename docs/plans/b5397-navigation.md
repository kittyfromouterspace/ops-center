# B-5397: navigation and information architecture

Status: **approved 2026-12-26, implemented** (all recommendations accepted;
see "Decisions" at the end).

Part of the UI review family (ui-review-2026-12). Labels follow the B-5402
glossary; the breadcrumb slot comes from B-5403; Mission Control's
drill-downs (Alerts, Activity, Platform health, Audit) are shared with
B-5404. See "Order across the five" at the end.

## Problem

Eight routes have no sidebar entry and at most one inbound link:
`/dashboard`, `/vms`, `/deployments`, `/build`, `/slo-attainment`,
`/incidents`, `/campaigns`, `/log-analysis` (plus `/missions`, reached only
by typing it). Several pages show the same data: Atlas and Nodes (server
cards, a databases table); `/deployments` and `/build` (the same
Deployment rows); `/backups` and the database page's backups tab; `/logs`,
`/log-analysis` and Host security events. Detail pages have no breadcrumb.
`@nav_paths` in `layouts.ex` still lists vms, projects, deployments and
build.

## Proposed sidebar

Labels are the B-5402 terms; each label is also the page title (rule 1
there). `(admin)` marks admin-only entries; role gating itself is B-5398's
ticket and this plan uses its predicate.

```
Mission Control            /
Approvals (admin, badge)   /approvals
Incidents (badge)          /incidents          badge = unreviewed count
Backlog                    /backlog
Documents                  /documents

MISSIONS  (header links to /missions)
  <one entry per mission, with status dot>

DELIVERY
  Deployments              /deployments        tabs: History · Builds
  Drift                    /drift
  SLOs                     /slo-attainment

INFRASTRUCTURE
  Servers                  /servers            tabs: Servers · VMs · Services
  Databases                /databases          tabs: Databases · Backups
  Logs                     /logs               tabs: Search · Findings
  Host security            /host-security
  Platform health          /platform           (new, from B-5404)
  Secrets                  /secrets
  Cost                     /cost-allocation

<add-on sections, unchanged>

ADMIN
  Audit (admin)            /audit              (Dispatch Audit + Drift actions, B-5404)
  Reboot waves (admin)     /reboot-waves
  Users                    /users
  System settings          /settings

PERSONAL
  Notifications            /notifications
  Account                  /security
```

Not in the sidebar, reached in one click:

| Page | Reached from |
|---|---|
| Alerts `/alerts` (new; today's `/dashboard` alert board and history) | Mission Control status strip and "Needs you" counts |
| Activity `/activity` (new; Mission Control's traffic, automation and changes, B-5404) | Mission Control |
| Campaigns `/campaigns`, `/campaigns/:slug` | mission Overview tab (B-5394) and the Backlog page |
| Detail pages (`/servers/:id`, `/vms/:id`, `/databases/:id`, `/deployments/:id`, `/incidents/:id`, `/backlog/:number`, `/documents/:id`, finding detail) | their list page; each gets a breadcrumb |

Every page is reachable from the sidebar in at most two clicks.

**Decision 1**: Approvals at the top (it is "needs you" work) or under
Admin as today. **Decision 2**: a DELIVERY section, or Deployments, Drift
and SLOs under the top block.

## Merges and redirects

| Old | New | How |
|---|---|---|
| `/dashboard` | `/alerts` | Alert board (with its URL filters) and alert history move to `/alerts`; failing health checks become a tab there; cluster mesh status moves to Servers > Services. `/dashboard` redirects with its query string. |
| `/atlas` | `/servers?tab=services` | Atlas's host services (Fusebox, HAProxy, WireGuard, Patroni) become the Services tab; its server cards are dropped (Servers tab has them); its databases table is dropped (Databases has it). |
| `/vms` | `/servers?tab=vms` | The VM list becomes a tab; `/vms/:id` stays (breadcrumb: Servers › VMs › name). |
| `/build` | `/deployments?tab=builds` | Build agent health and the build queue become the Builds tab; the duplicated Deployment rows go. |
| `/backups` | `/databases?tab=backups` | Fleet backups list as a tab; the per-database backups tab stays on the database page. |
| `/log-analysis` | `/logs?tab=findings` | Findings list as a tab. `/log-analysis/:id` stays as the finding detail (breadcrumb: Logs › Findings › id). |
| `/dispatch-audit` | `/audit` | B-5404 merges Drift's operator actions into it. |

Redirects are plain `redirect/2` routes in the router (a small
`RedirectController` with the target map), keep the query string, and stay
indefinitely, like the existing `/projects` redirects.

Host security events stay on Host security (they are security signals, not
log triage); Logs > Findings links to them where a finding names a host.

**Decision 3**: drop Atlas's server cards and databases table (recommended)
or keep a reduced Atlas as its own page.

## Breadcrumbs

`page_header` gets a `:breadcrumb` slot (B-5403). Every detail page sets
it, e.g. `Databases › app_db`, `Servers › VMs › vm-name`, `Missions ›
name › Settings` for the environments wizard. The top-level pages have no
breadcrumb.

## Code changes

- `OpsCenterWeb.Nav.sections/2`: the tree above; the section and item ids
  stay stable for `/nav` JSON consumers (Agents add-on). The parity test
  (every JSON link is in the rendered sidebar) stays.
- `components/layouts.ex`: drop the stale `@nav_paths` keys; active-item
  matching by path prefix so detail pages highlight their list entry.
- Router: new routes `/alerts`, `/activity`, `/platform`, `/audit`; the
  redirect map; `/dashboard`, `/atlas`, `/vms`, `/build`, `/backups`,
  `/log-analysis` index routes become redirects.
- `DashboardLive`, `AtlasLive`, `VmsLive`, `BuildContainerLive`,
  `BackupsLive` bodies move into the merged pages as function components
  (no LiveComponents), then the modules go.

## Tests first

- Reachability test: for every `live` route without a path parameter, the
  path is either a sidebar link, a tab of a sidebar page, linked from a
  sidebar page (rendered as admin), or a redirect. Red today for the eight
  orphans.
- Redirect tests: each old path redirects to its new path with the query
  string kept (`/dashboard?project=x` to `/alerts?project=x`).
- Nav tests: the tree per role (admin, user, mission user); Incidents badge
  shows the unreviewed count; sidebar label equals page title.
- Breadcrumb test on each detail page.

## Decisions (owner, 2026-12-26)

1. Approvals at the top of the sidebar.
2. A DELIVERY section (Deployments, Drift, SLOs).
3. Atlas's duplicated server cards and databases table are dropped.
4. Page names: **Alerts**, **Activity**, **Platform health**, **Audit**;
   `/security` is **Account**.

## As built

- Tabs are `?tab=` on the list page (`OpsCenterWeb.PageTabs`); the first
  tab is the bare path. Each tab is a function component module next to its
  page (`ServersLive.VmsTab`, `ServersLive.ServicesTab`,
  `DatabasesLive.BackupsTab`, `DeploymentsLive.BuildsTab`,
  `LogsLive.FindingsTab`).
- Servers > Services holds the cluster mesh (from `/dashboard`) and the
  capacity table (from `/atlas`). Atlas's HAProxy and Fusebox placeholder
  cards had no live data and were dropped; so was the VM card's "Restart"
  button, which did nothing.
- Deployments > Builds and Logs > Findings show only to fleet operators,
  like the pages they replace.
- `/alerts` (`AlertsLive`, was `DashboardLive`): Alerts tab (board with
  its URL filters, history) and Health checks tab (applications, failing
  checks, all checks). The old dashboard's server cards, counts and running
  deployments are dropped as duplicates of Servers, Mission Control and
  Deployments. Mission Control links to `/alerts` from its header.
- `/log-analysis/:id` is the finding page with a link back to
  `/logs?tab=findings`; an old `/log-analysis?id=X` link redirects to it.
- Backlog links to Campaigns from its header.
- `/activity` and `/platform` come with B-5404; breadcrumbs follow once the
  B-5403 `page_header` breadcrumbs are on main.

## Order across the five

1. B-5402 glossary (words).
2. B-5403 step 1 (breadcrumb slot, shared components).
3. **This plan.** It must land after B-5398's nav gating or be rebased on
   it; both edit `nav.ex`.
4. B-5394 mission page.
5. B-5404 Mission Control and Drift (fills `/activity`, `/platform`,
   `/audit`; until then those routes are not added).
6. B-5402 sweep.
