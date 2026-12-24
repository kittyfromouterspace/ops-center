# B-31: automatic MySQL and Redis failover

## Problem

The SQL host service (MySQL 8.4) and Redis run as one primary on the first
compute host and an async replica on the second. Nothing switches when the
primary host is lost, the roles always name the first compute host as
primary (so a normal Ansible run would undo a manual switch), a returning old
primary takes writes again, and no rule alerts on replication.

PostgreSQL does not have this problem: Patroni keeps a raft majority across
the two compute hosts and the db voter, fails over by itself, and every
HAProxy that routes to it asks the members who the leader is.

## Design: the Patroni pattern for MySQL and Redis

Three votes, the same three hosts as Patroni: both compute hosts and the db
voter.

**MySQL 8.4: Group Replication, single-primary.**

- Every member of `compute` + `db_voters` runs the MySQL container. The voter
  gets a small buffer pool and `group_replication_member_weight` 0, so it is
  only ever primary when it is the last member standing in a majority.
- The group elects a primary by itself (Paxos majority). A member that loses
  the majority cannot commit (writes block, never fork), and after
  `group_replication_unreachable_majority_timeout` it leaves the group with
  `exit_state_action = OFFLINE_MODE` (clients cut off, super_read_only on).
  A returning member rejoins as a secondary and catches up from the binary
  log (or with the clone plugin when the log is gone). No errant writes, no
  re-seeding by hand.
- Ansible owns the server flags. The group-membership state is not in the
  inventory: the role never names a primary, so a normal run after a failover
  changes nothing.
- The role creates the group once: when no member of the play is ONLINE in a
  group and none ever was (no persisted `group_replication_start_on_boot`), it
  bootstraps on the host that holds the data (the old async primary, or the
  first compute host on a fresh fleet), converts an async replica in place
  (its GTIDs are a subset, so recovery is incremental) and joins an empty
  member after resetting its own GTIDs. A member that has joined once gets
  `start_on_boot` persisted and rejoins on every restart. A full outage of all
  members is not bootstrapped automatically (that is how split brains are
  made); the runbook has the one command.
- Recovery user `opscenter_gr` (password derived from the root password, so
  there is no new vault secret; override with
  `mariadb_gr_recovery_password`).

**Redis: Sentinel.**

- A Redis instance on every member (the voter's has `replica-priority 0`, so
  Sentinel never promotes it) and a Sentinel next to each (quorum 2).
- Fencing: `min-replicas-to-write 1`. A master that cannot see any replica
  (isolated, or back after an outage) refuses writes; with the voter's
  replica there is always one replica while two hosts are up.
- redis.conf stays read-only and Ansible-owned. A small start wrapper asks the
  Sentinels who the master is and starts the instance as its replica, but only
  when a quorum agrees on the address (a replica throws its own data away).
  Without a quorum within 30 s it starts on its own data, follows nobody and
  takes no writes; the Sentinels re-point it. Sentinels do not wait for Redis
  to start. Sentinel's own state file lives in its data dir. (Review: the
  first version fell back to the bootstrap host, which after a failover and a
  full reboot would have resynced the new master from the old one.)
- `min-replicas-max-lag 3` stays below Sentinel's down-after (5 s), so an
  isolated master refuses writes before another is promoted (lab: 4.6 s with
  lag 4).

**Routing: `opscenter-dbcheck`, the Patroni REST API for both.**

- A small HTTP service on every member (mesh address, port 8011):
  `GET /mysql/primary` is 200 only when the local member is the ONLINE primary
  of a group whose majority it can see and it is writable;
  `GET /redis/primary` is 200 only when the local Redis is a master that has
  enough good replicas to accept writes. Everything else is 503.
- The HAProxy frontends on each compute host list every member over the mesh
  and `httpchk` that endpoint, so they follow the primary within seconds
  (`on-marked-down shutdown-sessions`, like the Patroni backends).

**Ops Center.**

- `MariaDBAdmin.replication_status/1` ignores Group Replication's own
  channels; for a secondary it reports the member's state and applier lag, for
  the primary nil, so `writable_hosts/0`, provisioning and the database sweep
  keep working.
- `MariaDBAdmin.group_members/1` reads the group view.
- New rules: `MysqlGroupDegraded` (no primary: critical; a member missing or
  not ONLINE, or fewer than three ONLINE: warning) and
  `RedisReplicationDegraded` (no master: critical; a master without a good
  replica or a replica whose link is down: warning).

**Switchover and drill as code.**

- `playbooks/sql-redis-switchover.yml -e target=serverN`: planned switch with
  `group_replication_set_as_primary` and `SENTINEL FAILOVER`.
- `playbooks/sql-redis-failover-drill.yml -e victim=serverN`: stops both
  services on one host, waits for the others to elect a new primary and
  checks a write through the HAProxy frontend, starts them again and checks
  that the host rejoins as a secondary.

## Not in this change

- Semi-synchronous loss bounds: Group Replication commits on a majority, so
  an acknowledged write survives the loss of any one host.
- The build agent and certificate issuance on the first compute host
  (separate ticket).

## Test plan

- Pest-equivalent ExUnit tests for the admin parsing, the sweep and the two
  rules (TDD).
- A local three-container rehearsal with podman: bootstrap, convert an async
  replica, join an empty member, kill the primary, check the election, the
  dbcheck answers and the rejoin; the same for Redis and Sentinel.
- The quality gate.
- On the fleet: role run one host at a time, the drill against the first
  compute host, `site.yml` re-run shows no changes.
