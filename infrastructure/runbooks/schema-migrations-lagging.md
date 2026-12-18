# Schema migrations lagging (code ahead of DB schema)

**Symptom:** Alert `<slug>/<server> serving with N un-run DB migration(s) —
code is ahead of the schema`. The replica heartbeats `health: ok` and serves
traffic, but its release ships Ecto migrations that never ran against the
project's database. Any request touching a missing table/column 500s with
`Postgrex` `42P01` (undefined_table) / `42703` (undefined_column).

This is the 2026-06-06 cafemanager class: 6 migrations silently un-run across
multiple deploys; every login 500'd (INSERT into a `refresh_tokens` table that
didn't exist) while `/health` stayed green — correctly, since `/health` only
answers "is Phoenix bound" (playbook P6) and deliberately never checks the DB.

The count comes from the in-VM heartbeat (`OpsCenter.Runtime.HeartbeatSender`,
B-103): `Ecto.Migrator.migrations/1` `:down` entries summed across the app's
running repos, surfaced as `ReplicaState.migrations_pending`. `nil` (old lib,
non-Ecto app) never alerts; the rule also stays quiet during/just after a swap
(the deploy pipeline runs `start_app → migrate → health_check`, so a brief
pending window is normal).

## Likely Causes

1. **`bin/migrate` died part-way on a pre-existing inconsistency.** The
   2026-06-06 wedge: a table existed in the DB but its version row was missing
   from `schema_migrations`, so every deploy's migrate died on
   `relation … already exists` *before* reaching the later migrations. The
   schema froze while deploys kept landing.
2. **The deploy's migrate step was skipped or failed silently** (pipeline bug,
   VM reaped mid-migrate). The complementary *gating* fix — migrate failure
   must fail the swap — is B-060's territory; this alert exists so the lag is
   visible even when gating misses.
3. **Manual rollback to an older DB state** while the code stayed new.
4. **An untrusted extension (`postgis`, `vector`) the app role can't create.**
   `mix ash_postgres.generate_migrations` emits `CREATE EXTENSION` into the
   app's own migrations, which run as the per-project DB owner, not a
   superuser → `42501 permission denied to create extension` (blog, 2026-09-27:
   the journey-tracker's `postgis` wedged 3 migrations). See Case D.

## Diagnostic Commands

```bash
# Which replicas are lagging, and by how many migrations
ssh -p 22 root@<leader> "sudo -u postgres psql -d ops_center -Atc \"
  SELECT p.slug, s.name, rs.migrations_pending, left(rs.observed_version,12)
  FROM replica_states rs
  JOIN projects p ON p.id=rs.project_id
  JOIN servers s ON s.id=rs.server_id
  WHERE rs.migrations_pending > 0 ORDER BY p.slug, s.name;\""

# Inside the VM: run the migrator and read its error output
fusebox-ctl ssh <vm-name> "/opt/app/bin/migrate"

# What's applied vs shipped (project DB)
ssh -p 22 root@<leader> "sudo -u postgres psql -d <project_db> -Atc \
  'SELECT version FROM schema_migrations ORDER BY version DESC LIMIT 10;'"
```

## Fix

**Case A — migrate simply didn't run:** run it.

```bash
fusebox-ctl ssh <vm-name> "/opt/app/bin/migrate"
```

The next in-VM heartbeat (≤10 s) drops `migrations_pending` to 0 and the
alert auto-resolves on the following tick.

**Case B — migrate dies on `relation "<table>" already exists` (the
2026-06-06 wedge):** a migration's objects exist but its `schema_migrations`
row is missing. Reconcile by recording the already-applied migration, then
re-run:

```bash
# 1. Identify the dying migration's version from the error output.
# 2. Confirm its objects really exist (don't blind-insert):
ssh -p 22 root@<leader> "sudo -u postgres psql -d <project_db> -c '\\d <table>'"
# 3. Record it as applied:
ssh -p 22 root@<leader> "sudo -u postgres psql -d <project_db> -c \
  \"INSERT INTO schema_migrations (version, inserted_at) VALUES ('<version>', now());\""
# 4. Re-run the migrator; repeat for any further wedged versions:
fusebox-ctl ssh <vm-name> "/opt/app/bin/migrate"
```

**Case D — migrate dies on `permission denied to create extension "<ext>"`:**
declare it in `inventories/production/group_vars/postgres.yml`
`postgresql_extensions` (`- db: <project_db>` / `name: <ext>`) so the superuser
creates it, apply on the leader (`ansible-playbook playbooks/create-databases.yml
-e db_target_host=<leader> --check --diff` first, or the single
`CREATE EXTENSION IF NOT EXISTS <ext>` as postgres), then recycle one replica
(`recycle_vm`) so its boot re-runs migrate. The app's own `IF NOT EXISTS`
migration then no-ops. The OS package must already be on every PG node
(`roles/postgresql`).

**Case C — the code/schema mismatch is the *intended* state** (e.g. you rolled
the DB back deliberately): roll the code back too — set the project's
`desired_version` to the matching older artifact on the project page, and let
the reconciler swap.

## Verification

- `migrations_pending = 0` for the replica in the diagnostic query above.
- The previously-500ing path returns 2xx.
- Alert resolves itself within two MonitoringTicks (~2 min).

## Related

- B-103 (this alert), B-060 (migrate-failure gating in the deploy pipeline).
- Playbook P6 — why `/health` must NOT check the DB; this alert is the
  complementary signal, not a reason to weaken P6.
