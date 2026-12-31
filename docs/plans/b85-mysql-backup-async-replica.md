# B-85: MySQL backups outside a group, and runbooks that cover MySQL

Follow-up to B-45, which gave `db-backup` an opt-in MySQL pass for the db
voter as a Group Replication member. An install that runs the async
primary/replica pair (two compute hosts, no voter member) can use the same
pass on the replica, but four things are missing.

## Where a MySQL dump runs (decision)

The pass stays what B-45 made it: `db-backup` dumps the **local** member,
inside the member's container.

| Topology | Host that runs the pass | Why |
| --- | --- | --- |
| Group Replication (three or more members) | the db voter | never takes writes, already the backup host |
| Async pair | the replica (second compute host) | the primary is not slowed |
| Single server | that server | `--single-transaction` takes no locks |

Considered and not chosen:

- **The backup host pulls over the mesh.** It needs a dump client on the
  backup host that matches the server's version, a network-reachable account
  and its password in a second place, and it moves the whole database over
  the mesh every night. The local pass needs none of that.
- **A dedicated backup user.** The pass runs `mysqldump`/`mariadb-dump`
  inside the container with the root password from the container's own
  environment (`MYSQL_PWD`, never a command line, never in the backup env
  file). A separate account would add one more secret to a host that already
  holds root's, and would have to be created on the primary. Not worth it
  while the dump never leaves the host unencrypted.

Dump flags are unchanged: `--single-transaction --quick --routines
--triggers --events`, with `--set-gtid-purged=OFF` on MySQL, one file per
database (`mysql-<db>_<ts>.sql.gz`). Local retention (`*.sql.gz`, 7 days) and
the off-site archive already include these files.

Off-site: a compute host uploads only while it is the PostgreSQL leader
(`db_backup_tarsnap_leader_only`, one writer per key). So on an async pair
the replica's MySQL dumps are local copies unless that host is the sole
uploader. The runbook says so; changing the upload model is out of scope.

## Changes

1. **An async replica must be healthy to be dumped.** Today a server in no
   group reports `NONE` and is dumped, whatever its replication state. A
   replica that stopped or lags would give an old dump with a fresh
   timestamp. New: when `SHOW REPLICA STATUS` returns a row (MySQL and
   MariaDB), both threads must run and the lag must be at most
   `MYSQL_MAX_REPLICA_LAG_SECONDS` (role variable
   `db_backup_mysql_max_replica_lag`, default 300). Otherwise the MySQL pass
   fails (`mysql:*` in `failed`, exit 1) and the log says why. No row
   (a primary or a standalone server): dumped as before. A group member keeps
   the B-45 check.
2. **A failed database listing fails the pass.** The schema list was read
   through a process substitution, which loses the query's exit status: a
   failed query looked like a server without databases and the run was green.
3. **`backup_stale` names the engine.** For a database that is not
   PostgreSQL the message reads `<name> (mysql)`, the metadata carries
   `engine`, and the hint names the MySQL pass and where it must be enabled.
4. **Runbooks.** `backup-stale.md`: a MySQL/MariaDB section (the pass is
   opt-in, where it runs, the failure lines and what they mean).
   `database-backups.md`: what is dumped, which host per topology, and
   restore: a test restore into a scratch database, and a restore into a
   live server or group.
5. `docs/upgrading.md` entry; the example inventory shows the setting.

## Tests first

- `test/infrastructure/db_backup_script_test.exs` (the real script with
  stand-ins on PATH): replica healthy, replica stopped, replica lagging,
  lag unknown, MariaDB replica field names, no replica row, failed listing.
- `test/ops_center/monitoring/rules/backup_stale_test.exs`: engine in the
  message and metadata; PostgreSQL message unchanged; hint mentions the pass.
- Role render: the env template carries the lag setting
  (`test/infrastructure/db_backup_role_test.exs`).

## Rollout

Nothing changes for hosts without the MySQL pass. Hosts with it get the new
script from `deploy-backups.yml`. An install on the async pair enables the
pass on its replica host (`db_backup_mysql_enabled: true` in that host's
vars).
