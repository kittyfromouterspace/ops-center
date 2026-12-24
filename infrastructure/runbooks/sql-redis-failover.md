# MySQL and Redis failover (B-31)

Alerts: `mysql_group_degraded`, `redis_replication_degraded`.

With three or more members (the compute hosts plus the db voter), the SQL
host service runs **MySQL Group Replication** and Redis runs **Sentinel**.
Both fail over by themselves, the way Patroni does for PostgreSQL. On each
compute host, HAProxy (`:3306`, `:6379` on the fc-bridge) sends guests to
whichever member `opscenter-dbcheck` (port 8011 on the mesh) reports as the
primary. Ansible never names a primary, so a normal `site.yml` run after a
failover changes nothing.

| | MySQL | Redis |
|---|---|---|
| Votes | the group (Paxos majority) | the Sentinels (quorum 2 of 3) |
| Never primary | the db voter (weight 0) unless it is the last member of a majority | the db voter (`replica-priority 0`) |
| Fencing | a member that loses the majority blocks writes, leaves after 30 s, goes `super_read_only` | a master with no replica in sync for 3 s refuses writes (`min-replicas-to-write 1`), before the Sentinels (5 s) promote another |
| Coming back | rejoins by itself (`start_on_boot`, persisted) as a secondary; after a network split it retries every 5 min for a week | the start wrapper follows the master a quorum of Sentinels names; without a quorum (30 s) it keeps its own data, takes no writes and lets the Sentinels re-point it |
| Typical switch time | about 20 s | about 6 s |

## Look

```sh
# MySQL: this member and the group (any member)
sudo opscenter-mysql-group state
sudo podman exec mariadb sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot --protocol=TCP -h <member-ip> -P 3307 \
  -e "SELECT MEMBER_HOST, MEMBER_STATE, MEMBER_ROLE FROM performance_schema.replication_group_members"'

# Redis: who the Sentinels say is master, and this instance's role
sudo podman exec redis sh -c 'REDISCLI_AUTH="$(cat /usr/local/etc/redis/sentinel.auth)" \
  redis-cli --no-auth-warning -h <mesh-ip> -p 26379 SENTINEL get-master-addr-by-name opscenter'
sudo podman exec redis sh -c 'REDISCLI_AUTH="$(cat /usr/local/etc/redis/sentinel.auth)" \
  redis-cli --no-auth-warning --user opscenter-admin -h <mesh-ip> -p 6380 INFO replication'

# What HAProxy sees
curl -s http://<mesh-ip>:8011/health
```

`opscenter-mysql-group` and the commands above print no secrets.

## Common cases

**A member is down or missing (warning).** The host or its container is
down. It rejoins by itself when it starts. If it stays out:
`systemctl restart mariadb` (or `redis`) on that host, then check `state`
again. A MySQL member that was away longer than the binary-log retention
(30 days) is refilled with the clone plugin automatically.

**A MySQL member is in ERROR or OFFLINE.** It lost the majority (network)
and left the group; it retries every five minutes for a week
(`mariadb_gr_autorejoin_tries`), then stays out until restarted. After the
network is back: `systemctl restart mariadb` there to rejoin at once.

**A Redis replica's link is down.** `systemctl restart redis` on that host:
the start wrapper asks the Sentinels for the master and follows it. It
follows only an address a quorum (2) agrees on: starting as a replica throws
the local data away, so it never guesses.

**Every Redis instance is a master with no replicas, writes fail with
NOREPLICAS.** They started while no Sentinel quorum answered (e.g. a reboot
of every host). Each kept its own data and refuses writes. Start the
Sentinels (`systemctl start redis-sentinel` on each member): they re-point
the instances to the master they recorded. Never `REPLICAOF` by hand
towards a guess: the instance you point loses its data.

**Two Redis masters (critical).** Normally a returning old master for a few
seconds, before the Sentinels demote it. If it persists, the Sentinels
disagree: check `SENTINEL get-master-addr-by-name` on all three, then
restart the stray instance (it comes back as a replica of the majority's
master). It takes no writes meanwhile (no replicas).

## Planned switch (maintenance)

```sh
ansible-playbook playbooks/sql-redis-switchover.yml -e target=server2
```

## Reboot waves (B-47)

A reboot wave handles MySQL and Redis the way it handles Patroni. It reaches
them through the host agent, which asks `opscenter-dbcheck` on its own
loopback listener (127.0.0.1:8011). That listener alone takes actions; the
mesh one HAProxy reads stays read-only.

- **Refused at preflight or dispatch.** These codes refuse the reboot:
  - `mysql_majority_at_risk`: not every configured member is ONLINE.
  - `redis_replicas_at_risk`: the master is missing a replica, or a link is down.
  - `redis_master_unclear`: zero or two masters.
  - `sentinel_quorum_at_risk`: `SENTINEL CKQUORUM` fails.
  - `host_agent_outdated`: a host's agent predates `Fusebox.DbCheck`.
  - `mysql_facts_unreadable`: a group exists but no host reports it.

  Fix the member first ("Look", "Common cases"); the wave never reboots
  around a member that is already down.
- **Switch before dispatch.** If the host holds the MySQL primary, the ONLINE
  secondary with the highest weight above 0 is promoted. The voter (weight 0)
  is never chosen. If the host runs the Redis master, a Sentinel on another
  host fails it over. Each switch must be verified within 30 s, or the wave
  aborts with `mysql_switch_unverified` / `redis_switch_unverified` and
  nothing is rebooted.
- **Rejoin.** The host is done only when every MySQL member is ONLINE and
  the Redis master again has every replica Sentinel knows. Until then the
  wave waits in `verifying` (and aborts after its verify deadline).

## Drill

```sh
ansible-playbook playbooks/sql-redis-failover-drill.yml -e victim=server1
```

Stops MySQL and Redis on the victim, checks a write through the other
compute host's HAProxy, prints the time it took, starts them again and
waits until the victim is back as a secondary and a replica. Sites see a
few seconds of errors while the primary moves.

## Full outage (no primary anywhere, critical)

Every MySQL member was down at the same time (all hosts rebooted at once).
The group does not restart itself after that, by design: bootstrapping the
wrong member would throw away the newest writes. The Ansible role refuses
too and points here. `opscenter-mysql-group bootstrap` also refuses when any
other member is unreachable or still in a group, when this member joined a
group before, or when it holds no data, so it cannot create a second group
next to a running one.

1. On every member, read `gtid_executed`:
   `sudo podman exec mariadb sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot --protocol=TCP -h <member-ip> -P 3307 -N -e "SELECT @@gtid_executed"'`
2. Pick the member whose set contains the others' (the most transactions).
3. On that member only:
   ```sql
   STOP GROUP_REPLICATION;
   SET GLOBAL offline_mode = OFF;
   SET GLOBAL group_replication_bootstrap_group = ON;
   START GROUP_REPLICATION;
   SET GLOBAL group_replication_bootstrap_group = OFF;
   ```
4. On each other member: `STOP GROUP_REPLICATION; SET GLOBAL offline_mode = OFF; START GROUP_REPLICATION;`
5. Check with `opscenter-mysql-group state` on each.

Redis needs nothing: the instances start on their own data without taking
writes, and the Sentinels (state on disk) re-point them to the master they
recorded once two of them run.

## Setup and first conversion

`site.yml --tags mariadb,redis` does it. On a fleet that ran the async pair,
the first run converts in place: the old primary creates the group (its
data stays), the old replica joins with an incremental catch-up, the db
voter joins empty and copies the data. Writes to MySQL stop for the minute
between the old primary's restart and the group's creation; plan for it.
Run it without `--limit`: the group play needs every member and fails
before deciding anything when one is missing or unreachable.

## Tables the group cannot replicate

Alert `mysql_tables_not_group_ready` (warning), or the role stops with
"Refuse to form the group over tables it cannot replicate", or
`opscenter-mysql-group bootstrap` answers `error=tables_not_group_ready`.

Group Replication refuses every write to a table that is not InnoDB or has
neither a primary key nor a unique key over NOT NULL columns. The site gets
an error on its first write to such a table; reads keep working.

1. List them on any member: `opscenter-mysql-group unfit-tables`
   (`db.table:no_primary_key` or `db.table:engine_<ENGINE>`).
2. Fix them in the app's migrations: add a primary key (an `id` column, or
   the pair of columns of a pivot table), or `ALTER TABLE ... ENGINE=InnoDB`.
   Don't change the schema by hand on a member: the change would not be in
   the app's code.
3. The alert clears on the next monitoring tick.

`sql_require_primary_key` is left off on purpose: it would also refuse
tables that have only a NOT NULL unique key, which the group accepts.

## Backups

The db voter dumps every MySQL database nightly with `db-backup` (role
`db_backup`, `db_backup_mysql_enabled: true` on the voter), from its own
member, so the primary is never slowed down. It dumps only while that member
is ONLINE; a member that is RECOVERING, OFFLINE or in ERROR may be behind, so
the run counts as failed (`mysql:*` in `failed`) and `backup_stale` fires
for the MySQL databases after 36 h.

Files: `mysql-<db>_<timestamp>.sql.gz` next to the PostgreSQL dumps, in the
same Tarsnap archive. They are taken with `--single-transaction` (no locks)
and `--set-gtid-purged=OFF`.

Restore one database into the running group, on the primary (through the
proxy on 3306 or on the primary's 3307):

    gzip -dc mysql-<db>_<ts>.sql.gz | podman exec -i mariadb sh -c \
      'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot'

The dump recreates the database (`--databases`). The group replicates the
restore to every member with new GTIDs.
