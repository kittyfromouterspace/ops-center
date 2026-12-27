# B-5398: role-aware UI

Status: **approved 2026-12-27** (both decisions as recommended). Branch
`plan/b5398-role-aware-ui`, stacked on B-5397 (both edit `nav.ex`).

Part of the UI review family (ui-review-2026-12). Words follow the B-5402
glossary.

## Problem

Role gating fails after the click instead of before it.

- The sidebar shows Users, System settings and Secrets to every user who is
  not a mission user. A `:user` who opens them gets an error banner and is
  sent back to `/`.
- With the default `USER_ROLE_SCOPE=member`, a `:user` is scoped like a
  tenant (B-4846), but the sidebar still shows them every infrastructure
  page (Mission Control, Servers, Databases, Host security, Cost, Drift,
  SLOs, Incidents, Backlog, Documents). Each one sends them to `/missions`
  with "Mission operators cannot access infrastructure".
- `/users` and `/settings` live in the general live session, not in
  `:admin_routes`; Settings runs the fleet API key query before its role
  check.
- Admin-only buttons render for everyone: incident Publish, Discard,
  Undismiss and Unpublish; Mission Control's verdict buttons and its links
  to `/approvals`; Run backup (Databases > Backups); the campaign verdict
  form; VM and server actions.
- `/campaigns` has no role gate, and `Campaigns.list_campaigns/1` reads with
  `authorize?: false`: a mission user sees every mission's campaigns.
- Settings' `remove_github_app` is not step-up guarded; `disconnect_github`
  is.

## Rule

**The sidebar shows a page only when the page will open for that user, and
a page shows an action only when that user may run it.** One predicate
decides both, so they cannot drift apart.

## Design

### One predicate: `OpsCenterWeb.Can`

`Can.can?(user, ability)` over `OpsCenter.Access`, the role source of
truth (B-4846):

| Ability | Who | Used by |
|---|---|---|
| `:fleet` | fleet operators (admin; `:user` when `USER_ROLE_SCOPE=fleet`) | infrastructure pages and their sidebar entries |
| `:admin` | platform admins | Approvals, Audit, Reboot waves, Users, System settings, Secrets; admin-only buttons |
| `:staff` | anyone but a mission user | Deployments, Logs (both filter rows to the user's missions) |

`require_infrastructure_access/1` and `require_admin/1` call it, and so does
`Nav.sections/2`. Templates call `can?(@current_user, :admin)`; it is
imported in `html_helpers`.

### Sidebar per role

| Role | Sees |
|---|---|
| Admin | everything (as B-5397) |
| `:user`, fleet scope | everything but the admin-only pages |
| `:user`, member scope (default) | Missions, Deployments, Logs, Personal |
| Mission user | Missions, Personal (as today) |

A member-scoped `:user` lands on `/missions`, as today.

### Routes

`/users`, `/settings` and `/secrets` move into `:admin_routes`
(`live_admin_required` runs before the page mounts). Each page keeps its own
check as a second line. Settings checks the role before its fleet API key
query.

### Actions: hide, or disable with a reason

- **Hide** an action the user's role can never run (a `:user` never
  publishes an incident).
- **Disable with a reason** (`disabled_reason`, B-5403) an action the user
  may run but cannot right now (nothing to approve, a run in progress).

This ticket hides: the incident Publish, Discard, Undismiss and Unpublish
buttons; Mission Control's verdict buttons and its Approvals links
(Approvals is admin-only); Run backup; the campaign verdict form; and the
VM and server actions that need an admin (each checked against its Ash
policy first, and listed in the PR). The event handlers keep their own
checks; hiding is not the guard.

### Campaigns

`Campaigns.list_campaigns/2` takes the actor and keeps only campaigns of
missions in `OpsCenter.Access.accessible_slugs/1`; a fleet operator sees
all. `/campaigns/:slug` refuses a campaign of a mission the user cannot see,
with the same "not found" as a missing one.

### Step-up

`remove_github_app` joins `SettingsLive`'s guarded events in
`OpsCenterWeb.StepUp`.

### Wording

The "INSUFFICIENT CLEARANCE // …" messages become plain sentences
(glossary): "You do not have access to that page." and "Only a platform
admin can do that." With the sidebar gated, a user meets them only through
an old link.

## Tests first (risk path)

- Sidebar/page parity, per role (admin, fleet `:user`, member `:user`,
  mission user): every sidebar href opens (`live/2` returns `{:ok, …}`, no
  redirect) for that user.
- `/users`, `/settings`, `/secrets` as a `:user`: redirected by
  `live_admin_required` before mount (Settings' fleet key query does not
  run).
- A mission user sees only their own missions' campaigns on `/campaigns`;
  another mission's `/campaigns/:slug` is not found.
- No admin-only button renders for a `:user`: incident page, Mission
  Control, Databases > Backups, campaign page, VM page, server page.
- `remove_github_app` without a recent TOTP confirmation does not run.

## Overlap with other tickets

B-5399 (Users) and B-5401 (Settings) are in progress in other worktrees.
This ticket touches those pages only in the router (moving the routes), in
Settings' mount order, and in the step-up list. Wording elsewhere on those
pages is theirs.

## Decisions (owner, 2026-12-27)

1. Actions a role can never run are hidden.
2. A member-scoped `:user` keeps Deployments and Logs, filtered to their
   missions.

## As built

- `OpsCenterWeb.Can.can?/2` (`:admin`, `:fleet`, `:staff`) drives the
  sidebar; templates import it. Infrastructure entries need `:fleet`;
  Secrets, Users and System settings need `:admin`; Deployments and Logs
  need `:staff`.
- `/secrets`, `/users` and `/settings` are in `:admin_routes`. Settings
  checks the role before its fleet API key query.
- Hidden from those who cannot run them: Run backup; server Drain and Bring
  online (admin-only in the Ash policy); VM Start, Stop and Restart (admin or
  a managing member, `Vm.can_restart_vm?/2`); incident Publish, Discard,
  Undismiss and Unpublish; Mission Control's verdict forms and Approvals
  links; the campaign verdict form.
- Campaigns: `Campaigns.list_campaigns(actor: user)` keeps the missions in
  `Access.accessible_slugs/1`. The index, the campaign page and the
  `/api/v1/campaigns` endpoints use it; another mission's campaign is not
  found.
- `remove_github_app` is step-up guarded.
- The page-guard messages are plain sentences. The mission page's own
  "INSUFFICIENT CLEARANCE" texts are left for B-5394 and the B-5402 sweep.
- Test support: `Factory.create!(:user, %{platform_role: :mission_user})`
  used to return a plain `:user`, so tests meant for mission users covered
  `:user`. It now sets the role; the 330 tests that use it still pass.

## Parity follow-up (fix/b5398-parity)

Browser test after the merge found pages that open by direct address
although they are not in the user's sidebar, and a scope gap in Logs.

- `/deployments` and `/logs` require `:staff`; `/alerts` (opened from
  Mission Control) requires `:fleet`. The rule is one `on_mount` hook,
  `{OpsCenterWeb.LiveUserAuth, {:require, ability}}`, with the same `Can`
  predicate as the sidebar. A refused user goes to `/missions` with "You do
  not have access to that page." (Alerts redirected mission users silently.)
- The Logs query for a scoped user is built by `OpsCenterWeb.LogsLive.Query`:
  `(their services) AND (what they asked for)`. The service must be one of
  theirs, the host a plain name, the level a known one, and the free search
  must have balanced brackets and quotes, no `|` outside quotes and no
  backslash. Before, a forged service or host value, or a search such as
  `x OR service:other`, read other missions' logs. Fleet operators keep the
  full LogsQL, pipes included.
- Test: every static page in the general live session, for admin, fleet
  user, member-scoped user and mission user, opens exactly when the sidebar
  shows it (or, for a linked page, when its rule allows), and otherwise
  refuses with the message.
