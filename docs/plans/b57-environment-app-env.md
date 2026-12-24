# B-57: APP_ENV follows the project's environment

## Problem

The Laravel and plain-PHP profiles always render `APP_ENV=production`
(`EnvBuilder.profile_core/3`), and `project.config` can't override a derived
key. A test project therefore runs as production. Production-only behaviour
gated the framework's way (`Schedule::...->environments(['production'])`,
`app()->environment('production')`) also runs on the test copy, for example a
yearly job against the test database.

The environments family (design B-5259 in PR #122,
`docs/plans/environments-design.md`; phase 1 B-5260 on main) already gives a
project `environment` (`:test | :live | nil`). This ticket makes the rendered
env follow it, so apps use their framework's own switch.

## Change

1. **EnvBuilder:** for `:laravel` and `:php_plain`, `APP_ENV` derives from
   `project.environment`:
   - `:test` → `"staging"`
   - `:live` and `nil` → `"production"` (unchanged)

   `nil` and `:live` projects stay byte-identical: the same env map and
   `desired_config_hash`. No config override of `APP_ENV`: every derived key
   stays non-overridable.
2. **No change for other profiles:**
   - `NODE_ENV` (nextjs) stays `production` in every environment. Next.js
     expects production builds; other values are non-standard and change
     build and runtime behaviour.
   - `MIX_ENV` for phoenix/otp is fixed when the release is built, not at
     runtime, so it is left alone.
   - flask and static have no equivalent.
3. **MCP `set_project_environment(project, environment)`:** admin-only, in
   FleetControl. `environment` is `"test" | "live" | null`. It marks an
   existing lone project as test (today only `add_project` or
   `link_environments` can set it, and linking needs a live project). It
   reuses the `EnvironmentLink` validation:
   - a linked test project stays test;
   - `environment_of` needs `:live`.

   A change that would break a link is refused with a hint to unlink first.
   Each call writes a typed `OperatorAction` row
   (`project_environment_set`) before the change, then its outcome.
4. **Rollout:** a Project update fires `SyncIntentAfterProject`, which
   recomputes `desired_config_hash` from `platform_env_map/2`. That map
   includes `APP_ENV` (it is not hash-excluded), so the normal config apply
   rolls the new value out. No new rollout path.
5. **get_env** adds a line with the effective `APP_ENV` (laravel and
   php_plain) or `NODE_ENV` (nextjs) and its source:
   `APP_ENV=staging (environment: test)`, or `production (default)`.
6. **Docs:**
   - `docs/profiles.md` (Laravel): APP_ENV follows the environment;
     `->environments(['production'])` keeps production-only scheduled jobs
     off test.
   - `docs/upgrading.md` under Unreleased.
   - The touch-points table in the environments design doc lives on PR #122
     and is not edited here. It should gain a row: "EnvBuilder: APP_ENV
     staging for test (B-57)".

## Tests (written first)

- **EnvBuilder:** laravel and php_plain with `:test` render `APP_ENV=staging`;
  `:live` and `nil` render `production`. Setting `APP_ENV` in
  `project.config` changes nothing.
- **Byte-identical:** for `nil` and `:live` projects, the env map and
  `ConfigHash.compute/1` equal the values before this change, so no existing
  project re-applies on upgrade.
- **Hash on change:** switching a project to `:test` changes
  `desired_config_hash`.
- **nextjs:** `NODE_ENV` stays `production` for a test project.
- **`set_project_environment`:**
  - sets and clears the environment;
  - refuses an unknown value;
  - refuses to move a linked test project off test;
  - refuses to move a linked live project off live;
  - writes the audit row;
  - refuses a non-admin actor.
- **get_env:** shows the effective value and its source.
- **Tool surface:** the policy classification and MCP tool lists include the
  new tool.

## Mutations

- `:test` still renders production.
- `nil` renders staging.
- Config override honoured.
- Validation bypassed (linked test moved off test).
- Audit row skipped.
