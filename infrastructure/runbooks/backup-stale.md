# Runbook — `backup_stale`

**Rule:** `OpsCenter.Monitoring.Rules.BackupStale` (B-821)
**Tier:** `:notify`, scoped per database
**Fires when:** a database's newest *successful* dump is older than 36 h, or it
has never been backed up at all.

---

## What this means

Backups do **not** run in ops_center. They run on the `db_voters` host —
**server3** — as `db-backup.service`, driven by `db-backup.timer` at ~02:00
daily. It `pg_dump`s each database to `/var/backups/postgres/`, uploads the set
to Tarsnap, prunes old archives, and writes
`/var/backups/postgres/last-backup.json`. At the end it POSTs the list of
databases that dumped **successfully** to
`/api/internal/backup_status`, which advances `Database.last_backup_at` for each
one.

So this rule firing means one of two quite different things, and the first check
tells you which:

1. **The backup genuinely failed** for that database, or
2. **The backup worked and the report didn't arrive** — the dump is fine, the
   control plane just doesn't know.

## Triage

```sh
ssh -p 22 root@203.0.113.13        # server3
systemctl status db-backup
journalctl -u db-backup -n 60
ls -la /var/backups/postgres/ | tail
```

Look for the per-database lines: `OK: <db> (<size>)` and `FAILED: <db>`, then
the summary `Dump complete: N succeeded, M failed`.

* **`M > 0`** → case 1. Read the `pg_dump` error immediately above the `FAILED:`
  line.
* **`M = 0` and recent** → case 2. The dump worked; the report is the problem.
  Check the script's POST to `/api/internal/backup_status` (bearer
  `INTERNAL_API_TOKEN`, same credential the B-118 witness prober uses) and
  confirm ops_center is reachable from server3.

## MySQL / MariaDB databases (B-45, B-85)

The alert names the engine: `Database backup stale: shop (mysql) ...`. These
are dumped by the same `db-backup` run, but only where **both** are true:

* the MySQL pass is on for that host: `db_backup_mysql_enabled: true`
  (`MYSQL_BACKUP_ENABLED=true` in `/etc/db-backup/db-backup.env`). It is
  **off by default**;
* a member of the SQL host service runs **on that host**. The pass dumps the
  local member inside its container; it never dials another host.

Which host that is depends on the topology (see
`database-backups.md`, "MySQL and MariaDB"): the db voter in a Group
Replication fleet, the replica host of an async pair.

**"NEVER been backed up" for every MySQL database** almost always means the
pass is not enabled anywhere, or is enabled on a host without a member. Check
the journal of the host that should run it:

```sh
journalctl -u db-backup -n 60 | grep -E 'MySQL|mysql'
```

| Line | Meaning | Do |
| --- | --- | --- |
| no `MySQL` line at all | the pass is off on this host | enable it in the inventory, run `deploy-backups.yml` for that host |
| `no container ... on this host` | pass on, no member here | enable it on a host that runs a member instead |
| `local member is RECOVERING/OFFLINE/ERROR, not ONLINE` | group member not in the group | runbook `sql-redis-failover.md`; the dump resumes by itself once it is ONLINE |
| `replication is not running (...)` | async replica stopped | fix replication first; a stopped replica holds old data |
| `replica is N s behind its source (limit M s)` | async replica lags | wait or find the cause; raise `db_backup_mysql_max_replica_lag` only if the lag is normal for this fleet |
| `replication lag is unknown` | the replica is not connected to its source | as for stopped replication |
| `could not list the databases` / `could not read the replication state` | the server did not answer the query | `systemctl status mariadb`, then re-run |
| `FAILED: mysql <db>` | that one dump failed | the dump error is just above the line in `/var/log/db-backup/` |

A refused pass is a **failed run** on purpose (`mysql:*` in `failed`, exit 1):
a member that is behind must not produce a backup that looks fresh.
PostgreSQL dumps of the same run are still taken and reported.

After fixing, re-run and look for `OK: mysql <db>` lines and
`Dump complete: N succeeded, 0 failed`. The alert clears on the next rule
evaluation after the report arrives.

## The known failure: recovery conflicts (B-821)

```
pg_dump: error: Dumping the contents of table "…" failed: PQgetResult() failed.
pg_dump: detail: Error message from server: ERROR:  canceling statement due to
         conflict with recovery
```

`pg_dump` runs against server3's **streaming replica**. Any dump that outlives
`max_standby_streaming_delay` is cancelled by WAL replay. Small databases finish
inside the window; the large ones (example_app ~5 GB, ops_center ~2.5 GB) do not —
which is why this presents as *some* databases silently missing rather than a
clean failure.

Fixed 2026-07-30 by two node-local Patroni parameters on server3
(`inventories/production/group_vars/db_voters.yml`,
`postgresql_local_parameters`):

```yaml
hot_standby_feedback: "on"
max_standby_streaming_delay: "900s"
```

Both are SIGHUP-reloadable. Apply with the **no-restart** playbook — the patroni
role's own task notifies a hard restart, which would demote a leader:

```sh
cd infrastructure
# run a no-restart playbook that templates only the Patroni config files
ssh -p 22 root@203.0.113.13 'patronictl -c /etc/patroni/patroni.yml reload ops_infra server3 --force'
```

If this recurs, the dump has grown past even the 900 s window — raise it, or move
the dump to the leader.

## Recovery

Re-run by hand and watch it through:

```sh
systemctl start db-backup
journalctl -u db-backup -f
```

Success looks like `Dump complete: 7 succeeded, 0 failed` followed by
`Tarsnap upload OK: …` and `=== Backup completed successfully ===`.

## Verify the offsite copy, not just the exit code

This is the lesson of the incident that produced this rule: for two weeks the
job uploaded to Tarsnap successfully **every night** while omitting the two
largest databases. A green run is not evidence; the archive contents are.

```sh
tarsnap --keyfile /etc/tarsnap/tarsnap.key --cachedir /var/cache/tarsnap \
        --list-archives | sort | tail -3

tarsnap --keyfile /etc/tarsnap/tarsnap.key --cachedir /var/cache/tarsnap \
        -tf db-all-full-<TIMESTAMP> | grep -oE '[a-z_]+_2026[0-9TZ]+\.sql\.gz'
```

Every expected database should appear (MySQL dumps as `mysql-<db>_<ts>.sql.gz`).
If one is missing, the backup is incomplete regardless of what the service
reported. A host that is not the off-site uploader (Tarsnap off, or a compute
host that is not the PostgreSQL leader) keeps **local copies only**: see
`database-backups.md`.

## Notes

* A **`nil`** `last_backup_at` on a database older than 36 h is `:critical`, not
  a warning — it has never been backed up.
* server3 is not yet in the `servers` table and posts no `host_facts`
  (**B-822**), which is why its failed unit did not surface via
  `ControlPlaneUnitFailed`. Until that lands, this rule is the only signal.
* `OpsCenter.Infrastructure.BackupManager`'s SSH pull path is **dead** — there is
  no `ssh` binary in the ops_center VM and `FC_DEFAULT_HOST` still names the
  decommissioned `server1`. Do not trust anything it reports.
