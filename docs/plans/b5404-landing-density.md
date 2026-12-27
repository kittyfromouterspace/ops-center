# B-5404: Mission Control and Drift density (landing page vs drill-downs)

Status: **approved 2026-12-26.** The owner accepted all four
recommendations: situations are anchors on Alerts › Situations (no detail
route yet); the page names Alerts, Activity, Platform health and Audit;
Mission Control keeps the Fleet block; labelling situations stays admin-only.

Done in two steps. **Step 1** (this branch): Alerts › Situations, Activity,
and the slimmer Mission Control. **Step 2**, after B-5396 (which rewrites
much of `drift_live.ex`) is on main: Drift, Platform health and Audit, and
the list filters the Needs you links point at on those pages
(`/drift?filter=paused`, `/audit?filter=failed`,
`/incidents?filter=unreviewed`, `/alerts?tab=alerts&filter=ack-expiring`,
`/logs?tab=findings&source=agent`). Until then those links open the right
page unfiltered.

Part of the UI review family (ui-review-2026-12). The new pages here
(Alerts, Activity, Platform health, Audit) are placed in the sidebar by
B-5397; words follow the B-5402 glossary; `<.time>` and the table come from
B-5403. See "Order across the five" at the end.

## Mission Control today

`mission_control_live.ex`, top to bottom: fleet traffic tiles; status strip;
release strip; Top situations (each with a one-click verdict form); "sage vs
you" agreement; **Needs you** (7 cards: approvals waiting, unreviewed
incidents, situations needing a human, paused intents, acks expiring (24h),
refused or failed (24h), ops-agent findings); **Automation at work** (4
cards: alert claims, builds in progress, swaps in progress, proposal
outcomes (7d)); **What changed (24h)**; **Fleet** (hosts by worst situation
band). "+N more" lines are not links; nothing links to Drift or Incidents;
there is no situation detail page.

## Proposed Mission Control

The one question: **is anything wrong, and does it need me?** It must fit
above the fold at 1440x900, and every count is a link.

Keep, in this order:

1. **Status strip** (as today), each segment links to its drill-down.
2. **Needs you**: one compact row of counts, not 7 cards. Zero counts are
   shown dimmed, not hidden, so the row does not jump.

   | Count | Links to |
   |---|---|
   | Approvals waiting | `/approvals` |
   | Unreviewed incidents | `/incidents?filter=unreviewed` |
   | Situations needing a person | `/alerts?tab=situations&owner=person` |
   | Paused missions | `/drift?filter=paused` |
   | Acknowledgements expiring (24h) | `/alerts?tab=alerts&filter=ack-expiring` |
   | Refused or failed (24h) | `/audit?filter=failed` |
   | Agent findings | `/logs?tab=findings&source=agent` |

3. **Top situations**: the top 5, each linking to its situation on
   `/alerts?tab=situations` (anchor per situation); "+N more" becomes a
   link "All N situations". The verdict form moves off this page (see
   below).
4. **Fleet**: servers by worst situation band (as today), each linking to
   the server page.
5. **Release strip**, only while a release is waiting or rolling out.

Move:

| Block | Goes to |
|---|---|
| Fleet traffic tiles | `/activity?tab=traffic` (tiles still open the mission's Observe › Traffic) |
| Automation at work (4 cards) | `/activity?tab=automation` |
| What changed (24h) | `/activity?tab=changes` |
| "sage vs you" agreement | `/alerts?tab=situations`, as an "Agent verdict vs yours" summary at the top |
| Verdict form | each situation on `/alerts?tab=situations`, with a confirm step and the chosen label shown in words (today it submits on one click and echoes raw values) |

**Alerts** (`/alerts`, created in B-5397 from `/dashboard`): tabs
**Situations** (new: all open situations, filters by band, owner, mission;
each situation expanded shows its why-lines, alerts, missions and the
verdict form), **Alerts** (active alerts with today's filters), **Health
checks** (failing first), **History**. A situation detail route
(`/alerts/situations/:id`) is **Decision 1**; recommended: anchors on the
tab first, a detail route only if the list gets long.

**Activity** (`/activity`, new): tabs **Changes** (default; deploys,
builds, config/secret/variable writes, 24h with a range picker),
**Automation** (claims, builds, swaps, proposal outcomes), **Traffic**
(fleet edge traffic).

## Drift today

`drift_live.ex` (1215 lines): Fusebox peers; converger divergence; search
index; Meili base snapshots; cluster overlay warning; the main table (12
columns: project, desired, artifact, server, observed, health, resources,
swap phase, last heartbeat, reconciler, actions, placement); dispatch modal;
cron edge rules; cron file vs DB; Databases panel. Dispatches write
OperatorAction rows that Dispatch Audit does not show. `format_time` says
"72h ago" instead of rolling over to days.

## Proposed Drift

"Does what runs match what should run?" Keep:

- **Main table**, fewer columns: Mission, Server, Desired, Running, Health,
  Swap, Last seen, Actions. Build hash, resources, reconciler decision and
  placement move into an expandable row detail. Filters: drift only (the
  default), paused, all.
- **Converger divergence** (it is version drift).
- **Cluster overlay warning** (it explains why rows are stale).
- The dispatch modal (admins), with sentence-case text.

Move to **Platform health** (`/platform`, new): Fusebox peers, search index,
Meili base snapshots, cron edge rules, cron file vs DB. These are platform
component checks, not version drift. **Drop** the Databases panel (the
Databases page has the same data).

**Audit** (`/audit`, replaces `/dispatch-audit`): one list of operator
actions with a type filter: dispatched approvals (today's page) and Drift
dispatches (OperatorAction rows). Columns: when, who, action, target,
reason, result.

Times on both pages use `<.time>` (B-5403): relative with day rollover,
UTC on hover.

## Tests first

- Mission Control: every count in Needs you renders as a link with the
  target above; "+N more" is a link; traffic, automation and changes blocks
  are not on `/`; a fixture with data for every block renders within a
  fixed number of top-level sections (5) as the above-the-fold proxy (a
  visual check at 1440x900 is done by hand and noted in the PR).
- Alerts › Situations lists all open situations; the verdict form is there
  with a confirm step; it is gone from `/`.
- Drift: the table has the 8 columns; platform panels are absent; Platform
  health shows them; no Databases panel.
- Audit shows a Drift dispatch's OperatorAction row and a dispatched
  approval.
- Relative time: 72 hours renders as "3 days ago".

## Step 2 as built (2026-12-27)

- Drift: 8 columns (Mission, Server, Desired, Running, Health, Swap, Last
  seen, Actions); build, resources, reconciler decision, placement and state
  in a `<details>` row detail; filters `drift` (default), `paused`, `all` as
  `?filter=`; Last seen uses `<.time format={:relative}>` (day rollover).
- Platform health at `/platform` (fleet operators, Infrastructure section):
  Fusebox peers, search index, Meili base snapshots, cron edge rules, cron
  file vs DB. The Databases panel is dropped. Drift keeps the converger
  divergence and the overlay warning.
- Audit lists operator actions (Drift dispatches, cron/process overrides,
  renames: when, who, action, target, reason, result) above the approved
  actions; `?filter=failed` shows only failures of either kind.
- Incidents honours `?filter=unreviewed`.
- Not in this step: `?filter=ack-expiring` on Alerts and the Agent findings
  link. The findings count is ops-agent backlog tickets, not log findings, so
  its link target needs its own small fix; both links open their page
  unfiltered until then.

## Decisions for the owner

1. Situation detail: anchors on Alerts › Situations (recommended) or a
   detail route now.
2. Page names **Alerts**, **Activity**, **Platform health**, **Audit**
   (shared with B-5397).
3. Mission Control keeps the Fleet block (recommended) or moves it to
   Servers too.
4. Who may label situations stays admin-only (as today; the gating is
   B-5398's).

## Order across the five

1. B-5402 glossary.
2. B-5403 step 1 (`<.time>`, table, badge, button with confirm).
3. B-5397 navigation (creates `/alerts` from `/dashboard`; adds sidebar
   entries).
4. B-5394 mission page (Observe › Traffic is the traffic tiles' target).
5. **This plan**: Alerts › Situations, Activity, Platform health, Audit,
   then the slimmer Mission Control and Drift.
6. B-5402 sweep.

B-5395 (first run) replaces Mission Control's bands with a checklist on an
empty install; this plan's layout is for an install with data, and the two
branches stay separate in the template.
