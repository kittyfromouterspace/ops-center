# Patroni Leader Absent

**Symptom:** No replication lag recorded for >1 minute, or replication lag >30 seconds. The database layer cannot accept writes reliably.

## Likely Causes

1. **Patroni leader switchover in progress.** A planned or unplanned failover is underway; writes are briefly paused.
2. **Patroni leader crashed.** The PostgreSQL primary died and replicas haven't promoted yet.
3. **Replication slot lag.** A replica is falling behind because of a long-running query or WAL accumulation.
4. **Network partition between Patroni nodes.** The cluster can't form a quorum; no leader is elected.
5. **Monitoring path failure.** `DatabaseMonitor` can't reach Patroni REST API or `pg_stat_replication`; the lag value is stale.

## Diagnostic Commands

```bash
# 1. Patroni cluster status
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "patronictl list"

# 2. Is the leader accepting writes?
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 5432 -U ops_center -d ops_center -c \
    'SELECT pg_is_in_recovery(), inet_server_addr(), now();'"

# 3. Replication status from the leader
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 5432 -U ops_center -d ops_center -x -c \
    'SELECT client_addr, state, sync_state, \
     pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS lag_bytes \
     FROM pg_stat_replication;'"

# 4. Patroni REST API health
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "curl -s http://localhost:8008/cluster | jq '.members[] | {name, role, state}'"

# 5. Check for long-running queries blocking replication
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 5432 -U ops_center -d ops_center -c \
    'SELECT pid, usename, state, query_start, now() - query_start AS duration, query \
     FROM pg_stat_activity WHERE state != \"idle\" AND now() - query_start > interval \"5 minutes\";'"
```

## Remediation

### Cause 1 — Patroni switchover

Wait 60s. Re-check `patronictl list`. Self-heals in most cases.

### Cause 2 — Leader crashed

If no leader is elected after 60s, force a failover:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "patronictl failover --candidate <healthy_replica>"
```

### Cause 3 — Replication slot lag

Identify the slow query and terminate it if safe:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 5432 -U ops_center -d ops_center -c \
    'SELECT pg_terminate_backend(<pid>);'"
```

### Cause 4 — Network partition

Restore the cluster overlay (`setup-cluster-networks.yml`). Patroni needs layer-2 connectivity between nodes for DCS consensus.

### Cause 5 — Monitoring path failure

If Patroni is healthy but `DatabaseMonitor` can't read `pg_stat_replication`, check PgBouncer:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "systemctl status pgbouncer"
```

## Escalation

If writes are failing and the cluster can't elect a leader, this is a full platform outage. Every project stops. The priority is:

1. Get *any* node accepting writes (even if it means losing replication temporarily)
2. Restore replication once the immediate fire is out
3. Post-incident review to determine why the failover didn't self-heal
