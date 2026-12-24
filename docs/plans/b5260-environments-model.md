# B-5260: environments phase 1: model, link, mission page switch

Part of B-5259 (design: `docs/plans/environments-design.md`, PR #122).

## Scope

1. `Project.environment` (`:test | :live | nil`) and `Project.environment_of`
   (on a live project: the slug of its test project). Migration.
   - `environment_of` only on `:live`; it names an existing `:test` project;
     never itself; at most one live project per test project.
   - `nil` keeps today's behaviour for every existing project.
2. Domain functions in `OpsCenter.Environments`:
   - `link(test_slug, live_slug)`: sets both environments, `environment_of`,
     and makes test the live project's build source (`artifact_source_slug`),
     with live's version pinned.
   - `unlink(live_slug)`: clears the link and the build source; both keep
     their `environment`.
   - `pair(slug)`: `%{test: project | nil, live: project | nil}` for either
     slug of a pair, or a lone project.
3. MCP: `add_project` accepts `environment`; `link_environments` and
   `unlink_environments` (admin, operator-write tools).
4. MissionLive: either slug of a pair opens the same page with a
   **TEST | LIVE** switch and a strip showing both sides' version and health
   and whether live is behind. With no live yet: a "Go live" placeholder
   (wizard: B-5261).
5. MissionsLive: a pair shows as one row.

## Tests first

- Resource validations (environment_of rules, uniqueness, nil unchanged).
- `link`/`unlink`/`pair`.
- MCP tools: admin only, their results.
- MissionLive: switch, pair resolution from either slug, placeholder.
- MissionsLive: one row per pair.

## Out of scope

Wizard, promote, anonymisation: B-5261..B-5264.
