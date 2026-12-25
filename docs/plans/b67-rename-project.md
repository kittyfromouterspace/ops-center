# B-67: rename a project (display name only)

## Problem
A project's display name cannot be changed. The raw `update_project` MCP tool
is forbidden for agents (`OpsCenter.Agent.Policy`), and the mission page
settings form has no name field. A wrong or outdated name stays forever.

## Change
1. **`Project :rename`** (new update action): accepts only `name`. No
   `SyncIntentAfterProject`, no composition materialisation, no certificate
   request: a display name is not part of the env surface, so the config hash
   is not recomputed and nothing restarts or reconciles. The `:update`
   policies apply as they are: a platform admin, or a member with role
   `owner`/`admin` (system projects: platform admins only).
2. **`name` gets a maximum length** (`Project.name_max_length/0`, 100
   characters) as an attribute constraint. Ash already trims strings and
   refuses an empty one.
3. **`FleetControl :rename_project`** (MCP tool `rename_project`, arguments
   `project`, `name`):
   - trims `name`; refuses empty input and anything over the maximum, with
     a message that names the limit;
   - the action policy (`Access.Checks.ProjectManagerArg`) allows a
     platform admin or an owner/admin member of the named project; anyone
     else gets `Forbidden` before any read, for a real and a missing slug
     alike (no slug leak). The write then goes through `Project :rename`
     with the caller as actor, so the Project policy checks it again;
   - an unchanged name returns "name unchanged" and writes nothing;
   - writes a typed `OperatorAction` row (`project_renamed`, reason
     `name "old" -> "new"`, outcome) and a log line, like the audited
     FleetControl actions (`set_project_environment`);
   - returns a short confirmation: `<slug>: name "old" -> "new"`.
   - The FleetControl resource policy stays admin-only for every other
     action; `rename_project` bypasses it only through `ProjectManagerArg`.
     That check is false without a named project, so the operator-write
     authz contract (every tool in that list refuses a plain user) holds,
     and AshAi lists the tool only for admin keys (it checks with an empty
     input). Owners rename from the mission page.
4. **`Agent.Policy`**: `rename_project` joins `@operator_write_mcp_tools`
   next to `set_project_resources` (exposed on `/mcp`, classified `:write`).
5. **Mission page**: the settings edit form (shown only when `can_manage`)
   gets a `Name` field. `update_config` renames through the same
   `FleetControl :rename_project` action when the trimmed name differs, and
   stops with the error flash if it is refused.
6. `docs/upgrading.md`: a "Next release" note.

## Not in scope
Changing the slug (it names databases, bridges, env and log streams).

## Tests (written first)
- rename changes only `name`; every other project field is unchanged;
- the intent's `desired_config_hash` (a sentinel value) and `updated_at` are
  unchanged, so `SyncIntent` did not run;
- an owner member may rename; a non-member (real or missing slug) and a
  viewer member are forbidden and the name stays;
- empty, blank-only and too-long names are refused; leading and trailing
  blanks are trimmed;
- an `OperatorAction` `project_renamed` row records the change;
- `rename_project` is an AshAi tool on the domain, classified `:write`, in
  `operator_write_mcp_tools` and `mcp_exposed_tools`, and its description
  names the read tool that observes it (`get_project_by_slug`);
- LiveView: the settings form shows the name field, and submitting a new
  name renames the project.
