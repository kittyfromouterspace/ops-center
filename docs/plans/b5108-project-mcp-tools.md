# B-5108: add, provision and build a tenant project over MCP

## Why

An installation cannot add a tenant project except through an rpc shell in
the control-plane VM. No screen, MCP tool or API creates one. An admin with an
API key still needs host access and hand-written Elixir. That blocked
installing the Agents add-on on a fresh fleet.

The provisioning step (`ProvisionWorker`) was suspended in B-1448 behind a
break-glass window, because of defects that are still there:

- it writes the generated secrets **unencrypted** into
  `Secret.encrypted_value` through the plain `:create` action;
- it ignores the result of every secret and binding write.

The third B-1448 defect, an unvalidated `database_name` in a root shell, was
fixed in B-4852 (`safe_identifier?/1`).

Owner decision 2026-12-21: repair the provisioning path first, then expose it.

## Design

### Repair `ProvisionWorker`

- Secrets go through `Secret.set_secret` (Cloak encryption).
- A re-run keeps the secrets that already exist instead of rotating them, so
  provisioning is idempotent.
- Every secret and binding write is checked. A failure stops provisioning
  with an error, before anything touches a host.

### Three admin MCP tools on `FleetControl`

These are next to `repin_project` and gated the same way (FleetControl
policy: `platform_role == :admin`).

**`add_project`** creates the `Project` row with a narrow set of fields:

- `slug`, `name`, `repo`, `stack`;
- `target_servers`, which must be registered servers;
- `port` (default 4000), `memory_mb`, `cpu_units`, `domain`;
- `branch`: a branch or tag, default `main`.

Internal fields (`vm_ip`, `network_id`, `release_cookie`, …) stay out; the
provisioner sets them. The raw `create_project` / `update_project` tools stay
forbidden.

**`provision_project`** enqueues `ProvisionWorker` for a project:

- It is refused, and logged through `ProvisioningGate.refuse!/2`, unless a
  break-glass window is open. The worker checks the window again.
- Optional `pg_extensions` from a fixed allowlist (`vector`, `pg_trgm`,
  `citext`, `pgcrypto`, `hstore`, `uuid-ossp`). They are created in the new
  database as the `postgres` superuser, right after `createdb`.

**`build_project`** queues a build of one commit through
`BuildIntake.record_push/3`, the same path the webhook and the head poller
use:

- Arguments are a full 40-hex sha and the ref it belongs to.
- It is for installs with no GitHub connection, where nothing else would start
  the first build.

### Not in scope

- Secret values: they still go through the UI, or `set_secret` with no value.
- Declarative provisioning (the reconciler creating databases), which would
  replace the worker later.

## Tests (red first)

- **ProvisionWorker secrets:**
  - stored encrypted, so they decrypt to the value and are not plaintext;
  - existing secrets are reused;
  - a failed write returns an error.
- **`add_project`:**
  - a non-admin is refused;
  - creates the project with the given fields;
  - refuses a bad slug, an unknown server and a duplicate slug.
- **`provision_project`:**
  - a non-admin is refused;
  - refused and logged with the window closed;
  - enqueued with it open;
  - an extension outside the allowlist is refused.
- **`build_project`:**
  - a non-admin is refused;
  - a short or invalid sha is refused;
  - queues a `BuildQueue` row and sets the intent's `desired_source_ref`.
- **Policy:**
  - the three tools are exposed as `:write`;
  - `create_project` / `update_project` stay forbidden.

## Docs

- Playbook 07 phase 5 names the tools as the preferred path.
- `docs/upgrading.md` gets a note.
