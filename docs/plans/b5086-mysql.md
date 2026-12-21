# B-5086: MySQL 8.4 as a host-service engine

## Why
Apps coming from MySQL 8 cannot be moved onto MariaDB with a plain dump and restore:
- MariaDB rejects `utf8mb4_0900_*` collations.
- JSON columns differ.
- The GTID model differs.

## Scope (this change)
- **`roles/mariadb`:**
  - `mariadb_engine: mariadb | mysql`, with the image, env names and server flags per engine.
  - MySQL runs with GTID on, `--mysqlx=OFF` (otherwise it listens on every interface), and `--host-cache-size=0` with a plain TCP check in HAProxy, so health checks can never get a host blocked.
  - The role refuses to switch engines on an existing data directory.
  - Optional `mariadb_innodb_buffer_pool_size`.
  - The primary and replica roles and the server ids now come from the compute group order. Before, every host defaulted to primary with `server_id` 1.
- **`MariaDBAdmin`:**
  - Host config `"engine": "mysql"` selects MySQL replication SQL: `SHOW REPLICA STATUS`, `CHANGE REPLICATION SOURCE … SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1`, `STOP/RESET REPLICA`, `@@GLOBAL.gtid_executed`.
  - Database and user SQL is shared.
  - MySQL seeding copies nothing; auto-positioning streams the primary's history to the replica. It requires two things:
    - The primary has purged no binlogs (`gtid_purged` empty). Otherwise the result is `:mysql_seed_requires_full_binlog_history`.
    - The replica has no user databases (`:mysql_replica_not_empty`). A freshly initialised replica's own GTIDs, from the image entrypoint, are reset with `RESET BINARY LOGS AND GTIDS`, so they can't become errant transactions after a failover.

## Not in this change (follow-ups)
- Seeding a replica from a MySQL primary that has purged binlogs (`mysqldump --set-gtid-purged`).
- `Database.engine` gets `:mysql` (monitoring label).
- A runbook for moving a managed MySQL 8 into the host service.

## Tests
- `test/ops_center/infrastructure/mysql_replication_integration_test.exs` (`external_containers`): two MySQL 8.4 containers with the role's flags. Covers replication, a provisioned database (with `utf8mb4_0900_ai_ci`) reaching the replica, refused seeding, and promotion.
- `infrastructure/tests/mariadb_engine.yml` via `test/infrastructure/mariadb_role_test.exs`: renders both engines for a two-host group.
- The MariaDB integration tests still pass.
