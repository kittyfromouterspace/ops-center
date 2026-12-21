# Read-only SQL replicas, writes to the primary only, all engines on Datastores

Ticket: to be filed (the backlog MCP rejected its key when this started). Follows B-5086.

## Why
- A MySQL replica takes direct writes. Every such write is an errant GTID that breaks the next failover.
- `DatabaseProvisioner.home_server/2` picks the project's first target server for MySQL/MariaDB DDL. A project placed on the replica host gets its database created **on the replica**: missing on the primary, and errant on top.
- The Datastores screen only shows PostgreSQL in practice. MySQL databases appear labelled as MariaDB, and Redis is missing entirely. The rows also do not say which engine holds them.

## Changes
1. **Role, MySQL:** replicas run `--super-read-only=ON`; the primary does not.
   - `MariaDBAdmin.promote_replica/1` turns `super_read_only` and `read_only` off at runtime, so a promoted MySQL replica takes writes at once. The inventory then has to name the new primary before the next role run (documented).
   - Seeding (`RESET BINARY LOGS AND GTIDS`) must keep working on a read-only replica (tested).
   - MariaDB is unchanged.
2. **Writes go to a writable host.** New `MariaDBAdmin.writable_hosts/0`: configured hosts that answer, replicate from nobody and have `read_only` off.
   - `provision`/`deprovision` pick the home server among those only. If several are writable, the old rule (project target first) still decides, so existing fleets behave as before.
   - With no writable host the result is `{:error, :no_writable_sql_host}` instead of a write to a replica.
3. **Datastores rows per engine:**
   - `Database.engine` adds `:mysql` and `:redis`. The identity becomes `[:engine, :name]`, so a MySQL database and a Redis user may share a project's name. Migration included.
   - **SQL sweep:** sizes and connections come from writable hosts only (replicas hold the same databases). The engine comes from the host config. `replication_lag_seconds` comes from the replicas (`Seconds_Behind_Source`/`_Master`).
   - **Redis sweep:** one row per project ACL user (not `default`, `opscenter-*`), with the connection count from `CLIENT LIST`. The instance is shared, so there is no size; `metadata` names the instance.
   - Prune per engine. The PostgreSQL sweep never touches non-PostgreSQL rows.
   - **UI:** each card carries an engine tag, plus a filter by engine. The detail page hides PostgreSQL-only parts for other engines.

## Tests
- Integration (`external_containers`, mysql:8.4): replica with `--super-read-only=ON`; seeding and replication work; a direct write to the replica is refused; promotion makes it writable.
- Ansible render test: the replica has `--super-read-only=ON`, the primary does not.
- Provisioner: a replica host is never chosen; no writable host gives an error; several writable hosts keep the old rule.
- Monitor: rows per engine; the PostgreSQL sweep leaves other engines alone; Redis users without system users; lag from replicas.
- LiveView: engine tags render; the filter works.
