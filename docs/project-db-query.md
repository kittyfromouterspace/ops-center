# Read-only project-DB query for agents (MCP)

**Status:** Design accepted 2026-07-09. Staged build under backlog family `agent-db-query-2026` (epic B-525).
**Scope:** Give agents a safe, read-only, SELECT-only SQL capability against a *tenant project's* database, addressed by project slug, locked to an explicit allow-list of projects, with no path to writes and no path to secret material.

This is a **new read interaction contract** — OpsCenter → tenant DB (read-only) — which does not exist today (OpsCenter's `Repo` is pinned to the `ops_center` DB and never crosses into a tenant DB). It is added under the manifest amendment in §2.11 / §3.7 of `docs/manifest.md`. It does **not** grant any infrastructure-mutating capability; it extends the read surface only.

---

## 1. The core decision: the fence is Postgres privileges, not SQL parsing

"SELECT-only, no secrets" is **not** enforced by inspecting the SQL string. A SQL allow/blocklist is trivially bypassed — writable CTEs (`WITH x AS (INSERT … RETURNING …)`), `SELECT … FOR UPDATE`, `pg_read_file()` / `lo_import()`, functions with side effects, `COPY … TO PROGRAM`, stacked statements. Any design that leans on "we checked it starts with SELECT" is wrong.

The durable fence is the **Postgres privilege layer**: a dedicated read-only role that *physically cannot* write, cannot reach another database, and cannot read the tables we deny. SQL parsing survives in the design **only** as early rejection and better error messages — never as the security boundary.

Defence-in-depth, each layer independently sufficient for its own job:

| Layer | Enforces | Where |
|---|---|---|
| **1. Per-project `<slug>_ro` PG role** | writes impossible, cross-DB impossible, secret tables revoked | Ansible / Postgres |
| **2. Read-only transaction + `statement_timeout`** | no writes even if a grant is wrong; no runaway queries | broker |
| **3. App-side project allow-list** | "certain DBs only" + slug → DB auto-selection | OpsCenter |
| **4. SQL guard** (single stmt; `SELECT`/`WITH…SELECT`/`EXPLAIN`; row/byte caps) | early rejection, bounded results | Ash action |
| **5. API-key → User actor + Ash policy + audit row** | who can call; full traceability | MCP boundary |

Compromising any one layer still leaves the query read-only and scoped: e.g. defeating the SQL guard (layer 4) hits a role that has no write privilege (layer 1) inside a read-only transaction (layer 2) against only the one database the broker dialed (layer 3).

---

## 2. Layer 1 — the read-only role (the actual fence)

No read-only role exists today. Only the per-project owner roles (`<slug>`) and the example_app worker login roles (`example_app_ingest`/`_build`/`_parse`), and the workers have **full owner privileges** (members of the owner role). We add one read-only login role per query-enabled project, following the exact B-198 worker-role pattern in `infrastructure/inventories/production/group_vars/postgres.yml` + `infrastructure/playbooks/create-databases.yml`.

Per project (`<slug>` shown as `example_app`):

```sql
CREATE ROLE example_app_ro LOGIN PASSWORD '…'
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION;
GRANT CONNECT ON DATABASE example_app TO example_app_ro;

-- inside the example_app database:
GRANT USAGE  ON SCHEMA public TO example_app_ro;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO example_app_ro;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO example_app_ro;  -- future tables auto-covered

-- the "no secrets" denylist (per-project; app/session/token tables):
REVOKE SELECT ON users, sessions, api_keys, tokens FROM example_app_ro;

ALTER ROLE example_app_ro SET default_transaction_read_only = on;      -- writes rejected at the role level
ALTER ROLE example_app_ro SET statement_timeout = '5s';
ALTER ROLE example_app_ro SET idle_in_transaction_session_timeout = '10s';
```

**Why explicit per-DB grants and NOT `pg_read_all_data`.** PG17's `pg_read_all_data` is cluster-wide: a role holding it reads *every* database's tables the moment it connects there — the opposite of "lock to certain DBs." Explicit per-DB `GRANT SELECT` + `ALTER DEFAULT PRIVILEGES` means the role is **table-read-blind outside its own database** — with no SELECT grant and no `pg_read_all_data`, a misrouted connection gets `permission denied` on every table there (verified live 2026-07-09: `example_app_ro` cannot read `ops_center.secrets`/`projects`). This is manifest §S4 (per-project isolation) extended to the read path.

> **Connect-level caveat (found in the 2026-07-09 deploy, tracked as B-539).** Postgres grants `CONNECT` on every database to `PUBLIC` by default, so a `<slug>_ro` role — like *every* existing project login role, including the owner — can still *connect* to another project's DB and run table-less/catalog queries; it just cannot read any table there. This is a pre-existing fleet-wide property, not something these roles introduce (verified: the `example_app` owner role has the same reach), and the tool is unaffected — the broker hard-refuses `ops_center` and derives the DB from the slug, so no agent path reaches it. Closing it at the connect layer (`REVOKE CONNECT ON DATABASE <db> FROM PUBLIC`) is **B-539** and hardens every role, not just `_ro`.

**Why NOT a member of the owner role.** The example_app worker roles are members of the owner role *on purpose* (they run migrations, need DDL, and `SET role = <owner>` so ownership never splits — B-198 / the 2026-07-04 ownership fix). The `_ro` role is the deliberate inverse: it is a member of nothing, so it inherits no write privilege from anywhere.

**Pool isolation for free.** PgBouncer keys transaction-mode pools on `(db, user)`, so `example_app_ro` automatically gets its own pool — agent queries can never exhaust the app's or the workers' connections. Same property the worker roles were created for.

**Denylist, not just Cloak.** ops_center's own DB (secrets, users, api_keys — Cloak ciphertext, password hashes) is **never** query-enabled; it is the control plane. For tenant DBs, the per-project `REVOKE SELECT` denylist covers auth/session/token tables so "no secrets" is honest at the privilege layer, not merely by convention.

---

## 3. Layer 2 — the connection broker

OpsCenter never connects to a tenant DB today; its `Repo` is pinned to `ops_center`. There is a proven pattern to copy: `OpsCenter.Infrastructure.PostgresMonitor` (`postgres_monitor.ex:171-179`) opens a short-lived `Postgrex.start_link` to the PgBouncer admin DB and `GenServer.stop`s it. New module `OpsCenter.Infrastructure.ProjectQuery`:

```elixir
# Host is derived, never stored: Topology.pgbouncer_ip(server) = 172.20.N.1 on serverN
{:ok, conn} =
  Postgrex.start_link(
    hostname: pb_ip, port: 6432,
    database: project.database_name,
    username: "#{project.slug}_ro",
    password: ro_password,          # from the ops_center Secret store, see §6
    ssl: false, pool_size: 1
  )

try do
  Postgrex.transaction(conn, fn c ->
    Postgrex.query!(c, "SET TRANSACTION READ ONLY", [])
    Postgrex.query!(c, "SET LOCAL statement_timeout = '5s'", [])
    Postgrex.query(c, sql, params)   # caps applied to the result; whole txn rolled back on exit
  end)
after
  GenServer.stop(conn)
end
```

Short-lived is the simplest correct choice and mirrors the existing monitor. (A tiny cached per-slug pool is a later optimisation only if call volume warrants it.) The transaction is always rolled back — the capability never commits anything, even a no-op.

The agent supplies **only `project` + `sql`** — host, port, credentials, and database name are all resolved server-side from the `Project` row + `OpsCenter.Topology`. It is structurally impossible for the agent to point the broker at an arbitrary host or database.

---

## 4. Layer 3 — "lock down to certain DBs only" + auto-selection

A per-project opt-in flag governs which databases are reachable at all:

- `Project.agent_query_enabled` (boolean attribute) — or, if we want it out of the tenant-editable surface, a config allow-list keyed by slug.
- The broker resolves the slug → `Project` row, asserts `agent_query_enabled`, then derives DB name + PgBouncer host. A slug that is absent or not enabled is refused **before any connection is opened**.
- **ops_center is never enabled** (control-plane DB; see §2).

This is exactly the "give them a project identifier that auto-selects the right DB, locked to certain DBs" requirement, expressed as data.

---

## 5. Layers 4–5 — the MCP tool

Three edits, matching the existing MCP extension pattern (`docs/architecture.md` / the tool map):

1. **Action.** A generic `action :run_project_query, :map do … run fn … end` on a new no-data-layer resource `OpsCenter.Domain.ProjectQuery` (the `FleetStatus` "Pattern B" template — a resource with no data layer whose actions run code and return maps). Arguments: `project` (slug, required), `sql` (required), `params` (optional list), `limit` (optional, default+hard cap). The `run` fn does the SQL guard (single statement; `SELECT` / `WITH…SELECT` / `EXPLAIN` only; inject/clamp a `LIMIT`; cap total returned bytes) then calls the broker.
2. **Register.** `tool :run_project_query, ProjectQuery, :run_project_query, description: "..."` in `lib/ops_center/domain.ex`.
3. **Expose.** Add `:run_project_query` to the policy allow-list in `lib/ops_center/agent/policy.ex` — nothing surfaces on `/mcp` without this. Because it reads **live tenant data** (more sensitive than the existing metadata `:observe` tools), give it its **own policy class** (`:db_query`) so it is separately revocable.

   **Access (B-531): a per-user `db_query_group` tag confines by mission group and overrides admin.** The resource `policies` have a single gate — `authorize_if OpsCenter.Domain.ProjectQuery.Checks.DbQueryAccess`:

   - **Tagged caller** (`User.db_query_group` set, e.g. `"example_app"`) — authorized iff the queried project's `mission_group` equals the tag. This **overrides admin**: a example_app-tagged key can never reach `other_app`'s DB and vice-versa. (A tagged caller can't reach an *ungrouped* project, since its nil group can't equal the tag — so a queryable project must carry a `mission_group`.)
   - **Untagged caller** — the default rule: a `platform_role: :admin` may query any enabled project; anyone else may query a project only if they are a member of it. So the fleet owner (untagged admin) keeps access to everything.

   Because `ProjectQuery` is a data-layer-less resource whose target project is an *argument* (a slug), not a row, the standard `relates_to_actor_via([:project, :memberships, :user])` gate cannot apply — the `SimpleCheck` carries the whole decision. The `db_query_group` tag (set by the admin-only `User.set_db_query_group` action) is read **only** by this gate, so confining a user's DB queries does **not** touch their Mission Control view, project pages, or any other tool. This deliberately avoids the `AutoMembership` coupling (every `@example.com` user is auto-joined to every project, so membership can't express per-user group confinement).

Every call writes an audit row (project, API-key → User, sql text, row_count, bytes, duration_ms, truncated?) — manifest invariant 6 (audit-traceable). Surface recent queries on a small LiveView or at least keep them queryable.

---

## 6. Credential: a dedicated read-only password

The `<slug>_ro` role has **its own password** (B-4852). It is stored as an encrypted Secret (`project_query` / `<slug>_ro`) and is never the app's `DB_PASSWORD`:

- Generate or rotate it with `mix ops_center.project_query.ro_credential <slug>` (or `generate_ro_credential/1` via `bin/ops_center eval`). This stores the new value and prints the `ALTER ROLE` statement once. Apply that as the database owner.
- Without a stored credential the broker refuses with `no_ro_credential`. `PROJECT_QUERY_SHARED_PASSWORD=true` restores the old shared-password lookup for installs that have not rotated yet.
- TLS: `PROJECT_QUERY_DB_SSL=off|require|verify` (default `off`, for a host-local pooler). `verify` checks the server against `PROJECT_QUERY_DB_CA_FILE`.
- PgBouncer keys pools on `(db, user)`, so `<slug>_ro` gets its own pool.

---

## 7. Manifest & security fit

- **No §1.1 violation** — read-only; it mutates no runtime infrastructure.
- **Consistent with the 2026-05-28 DB-access decision** — scoped, least-privilege roles; "no infra mutation over MCP" is preserved (this lane reads only).
- **Preserves §S4 per-project isolation** — one RO role per project, own PgBouncer pool, read-blind across DBs.
- **Threat-model addition** (`docs/playbook/02-security.md`): *Agent MCP query → write / cross-tenant read / secret read* — defended by the per-project `_ro` role, read-only transaction, per-project table denylist, and the app-side allow-list.
- **Caller scoping (B-531)** — a per-user `db_query_group` tag confines a caller's DB queries to one mission group and **overrides admin**, so a key tagged to group A cannot query group B's DB even if its user is a `platform_role: :admin`. This is the isolation that stops a per-group agent from querying the wrong project. The tag is read only by this gate — it does not restrict the user's other access. Untagged users fall back to admin-or-member.

---

## 8. Workstreams (family `agent-db-query-2026`)

| # | Ticket | What |
|---|---|---|
| W1 | B-526 | Per-project `<slug>_ro` PostgreSQL read-only role (Ansible + vault + PgBouncer userlist) |
| W2 | B-527 | `OpsCenter.Infrastructure.ProjectQuery` broker + `agent_query_enabled` allow-list + slug→DB resolution |
| W3 | B-528 | MCP tool `run_project_query` (Ash action + SQL guard + `:db_query` policy class) |
| W4 | B-529 | Query audit row + `/drift`-adjacent visibility surface |
| W5 | B-530 | Docs/runbook completeness: onboarding step for the RO role, runbook, threat-model + manifest cross-links, monitoring |

Build order is W1 → W2 → W3 → (W4, W5). Each step is additive and inert until the next lands: the RO role does nothing until the broker dials it; the broker does nothing until a project is `agent_query_enabled`; the tool is not on `/mcp` until allow-listed.
