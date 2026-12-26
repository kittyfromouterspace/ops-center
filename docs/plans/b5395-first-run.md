# B-5395: first-run experience

## Problem
A blank install shows empty pages and no next step. No screen can add a
mission. Empty states are one uppercase line that names no place ("Deploy
hardware to initialize", "Create a mission first"). Databases lists every
PostgreSQL database on the machine. Cost opens on the previous month, which
is empty on a new install.

## What this branch does
1. **`OpsCenterWeb.FirstRun`** (new module, no shared file edited):
   - `empty_guide/1`: an empty state with one sentence and an `:action`
     slot. Its attributes and slot are those of `empty_state` in
     `ops_center_ui` 1.2.0 (B-5403). `origin/main` pins v1.1.0 when this
     branch starts, and that `empty_state` has no action slot. Once 1.2.0 is
     on main, each `<FirstRun.empty_guide>` becomes `<.empty_state>` with no
     other change.
   - `steps/1` and `checklist/1`: the first-run checklist (add a server, add
     a mission, connect GitHub, turn on two-step sign-in), each step done or
     not from what the database says, each with a link to where it is done.
   - `doc_url/1`: links to the setup guides in the public repository.
2. **Missions (`/missions`)**:
   - a page header with the action "Add a mission" (admins);
   - the form at `/missions?new=1`: name, slug, repository, stack, branch,
     servers. It runs `FleetControl :add_project` as the signed-in admin
     (the action the MCP tool `add_project` runs), then opens the new
     mission's page, where "Provision" already exists;
   - `create_mission` is a step-up event (`OpsCenterWeb.StepUp`): the
     repository decides which code runs on the servers;
   - with no missions: the checklist for admins, a plain sentence for
     everyone else.
3. **Empty states with a next step** on the list pages that stay: Servers,
   Databases, Deployments, Secrets (secrets, environment variables, no
   missions), Users, Incidents, Logs, Reboot waves, Cost.
4. **Databases** shows the databases OpsCenter manages (a mission's
   database, OpsCenter's own, and every MySQL, MariaDB and Redis row, which
   only exist when configured). Other PostgreSQL databases on the same
   cluster are one click away ("Show other databases (N)"). The monitor and
   its rows are unchanged: docs/manifest.md §1.4 makes the catalog the
   source of truth, and Drift relies on seeing databases nobody owns.
5. **Cost** opens on the current month when no earlier month has been
   stored.

No migration.

## Not in this branch
- **The seed fix** (`priv/repo/seeds.exs`, `{:ok, nil}` matched as
  "exists"): B-5396 fixes it. This plan assumes it is fixed.
- **Mission Control's first-run checklist**: `mission_control_live.ex` is
  being rebuilt under B-5404. `FirstRun.checklist/1` is ready to be rendered
  there; this branch renders it on Missions.
- **Drift** (the `mix ops_center.control_plane.backfill` text and the
  database list): `drift_live.ex` belongs to B-5404.
- **Pages B-5397 removes** (`dashboard_live.ex`, `atlas_live.ex`,
  `vms_live.ex`, `build_container_live.ex`, `backups_live.ex`): B-5397 is
  not on `origin/main` when this branch starts, so their empty states wait
  for the tabs that replace them.
- **The mission page** (`mission_live.ex`, B-5394) and `nav.ex` (B-5397).

## Order
1. This plan, pushed.
2. Failing tests, then: `FirstRun`; Missions header, form and checklist;
   empty states; Databases scope; Cost default month.
3. Gate, push, attest.

## Tests
- `test/ops_center_web/first_run_test.exs`: steps reflect servers, missions,
  GitHub and 2FA; the component renders links.
- `test/ops_center_web/live/missions_create_test.exs`: header and action,
  form at `?new=1`, a mission is created and opened, validation errors stay
  on the form, a non-admin gets neither action nor form, step-up asks for a
  code when the confirmation is stale.
- `test/ops_center_web/live/empty_states_test.exs`: each list page, empty,
  says what to do next in sentence case, with a link where there is one.
- `test/ops_center_web/live/databases_live_test.exs`: managed by default,
  the rest behind the toggle.
- `test/ops_center_web/live/cost_default_month_test.exs`.
