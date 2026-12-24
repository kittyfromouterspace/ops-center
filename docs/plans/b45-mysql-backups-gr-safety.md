# B-45: MySQL backups, Group Replication guards and an 8.4 group test

Follow-up to B-31 (MySQL Group Replication). Four gaps.

## 1. Nightly MySQL backups, taken on the voter
`db-backup` dumps PostgreSQL only. MySQL databases are never backed up
(`BackupStale` already fires for them). Backups run on the db voter, the
replica that never takes writes, so production is not slowed.

- `db-backup` gains an optional MySQL pass (`MYSQL_BACKUP_ENABLED`, role var
  `db_backup_mysql_enabled`, default false; container
  `db_backup_mysql_container`, default `mariadb`).
- It dumps the **local** member, and only when it is ONLINE in the group or
  runs no group at all. A member that is RECOVERING, OFFLINE or in ERROR may
  be behind, so it is a failed run, not a silent stale dump.
- `mysqldump --single-transaction --quick --routines --triggers --events
  --set-gtid-purged=OFF --databases <db>` (no locks; GTIDs off so a restore
  into a running group gets new GTIDs on the primary). With a MariaDB image,
  `mariadb-dump` without the GTID flag. The root password is read inside the
  container from its own environment and never appears on a command line.
- Files `mysql-<db>_<ts>.sql.gz` (no clash with a PostgreSQL database of the
  same name), `gzip --rsyncable`, the same local retention, the same Tarsnap
  archive.
- PostgreSQL stays optional too: a host with only MySQL works.
- Report: the status file gains `sql_engine` (`mysql` / `mariadb`) and
  `sql_databases`. `/api/internal/backup_status` records them against the
  `(engine, name)` row (`Database.record_backup` accepts `engine`, default
  `postgresql`). A report with only MySQL successes is accepted. Old scripts
  and old controllers keep working (fields are additive).

## 2. Tables Group Replication cannot replicate
GR refuses writes to a table without a primary key (or a NOT NULL unique key)
or not on InnoDB, at write time.

- `opscenter-mysql-group state` reports `unfit_tables=<n>`; `bootstrap`
  refuses with `error=tables_not_group_ready <db.table:reason ...>`.
- `group.yml` asserts before forming a group that no member has unfit
  tables, naming them.
- New rule `MysqlTablesNotGroupReady` (warning): on fleets that run a group,
  the primary is asked for unfit tables, so a migration that adds one is
  seen at once. `sql_require_primary_key` is NOT turned on: it would also
  refuse tables with a NOT NULL unique key (e.g. Prisma's implicit
  many-to-many tables), which GR accepts.

## 3. The async tools refuse group members
`MariaDBAdmin.promote_replica/1`, `configure_replica/5` and `seed_replica/3`
return `{:error, {:group_replication_member, state}}` when the target is in a group
(any MEMBER_STATE for itself in `replication_group_members`). The mix tasks
print it. Promoting a GR secondary would lift `super_read_only` and fork its
GTID history.

## 4. A MySQL 8.4 group test
`test/ops_center/infrastructure/mysql_group_integration_test.exs`
(`:external_containers`, like the other container tests; run with
`mix test --include external_containers`): three `mysql:8.4` containers.

- Form the group with `opscenter-mysql-group` itself.
- `writable_hosts/0`, `group_members/1` and `mysql_replication/2` against a
  real group.
- The guards from part 3.
- The unfit-table check from part 2.
- Failover when the primary stops, and its rejoin.
- A `db-backup` MySQL dump on a secondary restored into a scratch server.

## Tests first
- `test/infrastructure/db_backup_script_test.exs`: run `db-backup` with stub
  `podman`/`sudo`/`curl`/`tarsnap` on PATH (env file path overridable).
- Controller and `Database.record_backup` tests for the engine.
- Pure tests for the guard and the new rule.
- Role render tests for the new env and the assert.

## Rollout (after release, with the owner's go)
`db_backup_mysql_enabled: true` for `db_voters` in the deployment inventory, once
server3 is a group member (B-31 rollout). Until then the voter has no MySQL.
