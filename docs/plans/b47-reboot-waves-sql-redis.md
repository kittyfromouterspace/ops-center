# B-47: reboot waves move the MySQL primary and the Redis master first

Reboot waves handle Patroni only (`PatroniSwitchover`). Since B-31, MySQL
(Group Replication) and Redis (Sentinel) also have a primary and a
three-member majority. Without this, a wave:

1. reboots the MySQL primary / Redis master unplanned (≈23 s / ≈6 s outage
   instead of ≈1 s);
2. reboots a host while another member is down (majority lost: no writes);
3. reboots the next host while the previous MySQL member is still
   RECOVERING (the same loss).

## Path (owner's choice: the host agent)
OpsCenter's guest cannot reach the Sentinels or dbcheck (mesh-only, B-31).
fusebox on each host asks the local `opscenter-dbcheck` instead:

- `opscenter-dbcheck` gains a second listener on `127.0.0.1:8011`. The mesh
  listener stays read-only (HAProxy's checks); the loopback one also takes
  the two actions:
  - `GET /health`: as today, plus `member_weight` for MySQL.
  - `GET /redis/sentinel`: the local Sentinel's master address and
    `SENTINEL CKQUORUM` (quorum reachable and a majority to authorise a
    failover).
  - `POST /mysql/promote`: `group_replication_set_as_primary(@@server_uuid)`
    on this member (ONLINE secondary with weight > 0 only).
  - `POST /redis/failover`: `SENTINEL FAILOVER <master>` on the local Sentinel.
- ops-center-host: `Fusebox.DbCheck` (`health/0`, `sentinel/0`,
  `promote_mysql/0`, `failover_redis/0`), HTTP to 127.0.0.1:8011 only.
- core: `Maintenance.SqlRedisSwitchover`, injected like `PatroniSwitchover`
  (`:reboot_wave_sql_redis_mod`).

## What the wave does
- **Fence** (preflight, and again right before dispatch), on every connected
  host's facts:
  - MySQL (when the hosts report a group): every member ONLINE, so the
    reboot leaves a majority.
  - Redis (when the hosts report Sentinel): every other instance is the
    master or a replica with its link up, and a Sentinel on another host
    answers CKQUORUM OK.
  - A host whose agent has no `Fusebox.DbCheck` while a MySQL group exists
    (`MariaDBAdmin.group_members/1`): refused, "update ops-center-host".
- **Switch** (after approval, right before dispatch, after Patroni's):
  - the host is the MySQL primary: promote the ONLINE secondary with the
    highest weight > 0 (never the voter, weight 0), verify within 30 s;
  - the host runs the Redis master: SENTINEL FAILOVER through another host's
    Sentinel, verify within 30 s that another host is master with a good
    replica.
  Any failure aborts the wave; nothing is rebooted.
- **Rejoin** (verifying → done): the host's MySQL member ONLINE with every
  member ONLINE, and its Redis a replica with the link up (or a master with
  replicas). Fleets without a group or Sentinel: unchanged.

## Tests first
- `test/ops_center/maintenance/sql_redis_switchover_test.exs`: the pure
  decisions (fence, candidate, rejoin) over facts maps; the switch with an
  injected RPC.
- `reboot_wave_test.exs`: the wave calls fence/switch/rejoin at the right
  steps, aborts on refusal, waits on rejoin.
- dbcheck: the routing (actions only on loopback) and the action commands,
  exercised by loading the script in Python from ExUnit.
- host repo: `Fusebox.DbCheck` against a `Req.Test` stub.
