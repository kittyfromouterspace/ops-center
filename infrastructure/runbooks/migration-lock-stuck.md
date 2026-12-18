# Runbook: migration lock stuck (`MigrationLockStuck`)

**Alert:** one or more connections have held/waited on `LOCK TABLE schema_migrations` for too long. Fresh deploys and VM boots will hang in `ExampleApp.Release.migrate` (or any Ecto migrate) until the lock is released.

**Origin:** the 2026-06-25 exampleapp outage — a migrate was reaped mid-run, leaving its connection `idle in transaction` holding the lock; with no `lock_timeout`, every subsequent migrate (web/ingest/build/parse, all hosts — 136 of them) piled up waiting forever. Every fresh web boot hung in migrate before binding `:4000` → `app.example.com` 503. See `docs/incidents/2026-06-25-exampleapp-down-fresh-boot-migrate-hang.md`.

## Diagnose (on the Patroni leader)

Find the leader: `patronictl -c /etc/patroni/*.yml list` (Role = Leader). SSH there (`ssh -p 22 root@<leader>`), then:

```sql
-- holders + waiters on the migration lock, oldest first
sudo -u postgres psql -d <db> -c "
SELECT pid, datname, usename, state, wait_event, now()-xact_start AS age, left(query,60)
FROM pg_stat_activity
WHERE query ILIKE '%schema_migrations%'
ORDER BY xact_start;"
```

The dangerous row is `state = idle in transaction` with `granted = t` on the lock — that's the **holder** blocking everyone else. The `active`/`Lock`-waiting rows are the **waiters**.

## Fix

Terminate the stuck holder (and, if a pileup formed, the waiters) — these are migrate connections, not app traffic (app queries don't lock `schema_migrations`), so this won't drop serving:

```sql
-- run from a session whose OWN query does NOT match the filter (filter by lock
-- membership, exclude self) so you don't terminate your own psql:
sudo -u postgres psql -d <db> -c "
SELECT count(*) FROM (
  SELECT pg_terminate_backend(a.pid)
  FROM pg_stat_activity a JOIN pg_locks l ON l.pid = a.pid
  WHERE l.relation = 'schema_migrations'::regclass AND a.pid <> pg_backend_pid()
) x;"
```

Verify clear: `SELECT count(*) FROM pg_locks WHERE relation='schema_migrations'::regclass;` → 0. Fresh boots then migrate (usually a no-op) and serve within a few minutes.

## Prevent

> **B-1037 (2026-08-09) — do not trust the per-app bounds.** The per-connection
> `lock_timeout` / `idle_in_transaction_session_timeout` that B-733/B-757 added
> to six migration paths across five repos are **inert in production**. Every
> app reaches Postgres through PgBouncer in `pool_mode = transaction` (:6432),
> where a session-level `SET` commits as its own transaction and the migration
> that follows can be assigned a different backend. Ecto's `after_connect:` and
> `repo.checkout/1` pin the connection on the *Ecto* side only. This is why the
> wedge recurred three times with a "fix" in place each time.
>
> The bound that actually applies is the **cluster-wide** one in the Patroni
> DCS (`infrastructure/roles/patroni/templates/patroni.yml.j2`), because the
> server applies it at backend start where no pooler can lose it. Check what is
> really in effect before believing any code comment:
>
> ```bash
> sudo -u postgres psql -c \
>   "SELECT name,setting,source FROM pg_settings
>     WHERE name IN ('lock_timeout','idle_in_transaction_session_timeout');"
> ```
>
> `source = default` and `lock_timeout = 0` means unbounded, whatever the app
> code says. Expected today: `lock_timeout = 90000` / `idle_in_transaction_
> session_timeout = 300000`, both `source = configuration file`.
>
> **Check it on an app-path connection, not just as `postgres` on the host** —
> the whole failure was a bound that existed on one connection and not the one
> that mattered. Through PgBouncer, as the app role:
>
> ```bash
> psql -h 172.20.N.1 -p 6432 -U <slug> -d <db> \
>   -c "SHOW lock_timeout" -c "SELECT inet_server_port()"
> ```
>
> (the password in `/etc/firecracker/<slug>.env` is URL-encoded — decode `%2F`
> before use).

- **Cluster-wide `idle_in_transaction_session_timeout = 5min`** (B-108, Patroni
  DCS). Bounds a *holder* — an abandoned session self-releases the lock. This is
  what ended the 2026-08-09 incident on its own.
- **Cluster-wide `lock_timeout = 90s`** (B-1037, Patroni DCS). Bounds a
  *waiter*, which is what makes the pile-up impossible: the second waiter errors
  out instead of joining a queue that only grows. Both halves are needed and
  neither substitutes for the other.
- **example_app `Release.migrate`** also pins both per-connection — retained as
  defence in depth, but see the warning above: it does not survive the pooler.
- **Reconciler** no longer declares an HTTP project `:converged` on a never-started app (heartbeat-`:ok` ≠ serving), so a migrate-hung web VM holds `:await_heartbeat` and the old VM keeps serving instead of 503-ing.
