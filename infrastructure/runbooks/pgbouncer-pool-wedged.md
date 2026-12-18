# Runbook — `pgbouncer_pool_wedged`

**Rule:** `OpsCenter.Monitoring.Rules.PgBouncerPoolWedged` (B-2252)
**Self-heal:** `OpsCenter.ControlPlane.Convergers.PgBouncerPool` (`PGBOUNCER_POOL_CONVERGER_MODE`, default `authoritative`; set `shadow` or `disabled` to back off)
**Tier:** notify, critical. Notifies after a 10-minute grace so the converger can act first.

## What this is

One host's PgBouncer holds **zero** connections to the Patroni leader for a
database that host's VMs use, while other hosts hold theirs. The pool is wedged,
not idle: a pool with clients keeps `min_pool_size` (5) server connections, and
every app holds a persistent Ecto pool.

The incident that produced this rule: on **2026-10-24 12:24 UTC**, server4's
PgBouncer (1.25.2) hit one `connect timeout (age=15s)` to the leader for the
`example_app` pool, then a cancel-request storm, and never recovered. For 22 hours
both server4 example_app VMs were DOWN in HAProxy. The ingest writer runs only
there, so ingestion stopped. Heartbeats, deploy status and client-slot counts
(20%) all read healthy. The in-cluster agent blamed server5 and proposed killing
backends there, which would have been wrong.

## **Symptom**

- Alert `pgbouncer_pool:<server>` naming the wedged databases.
- On that host, the projects' VMs log `query_wait_timeout` and/or
  `no more connections allowed (max_client_conn)`. `/health` times out, and
  HAProxy shows the host's line `DOWN` / `L7TOUT`.
- `AppDegraded` with `db_ok: false` on that host's replicas only.
- `PgBouncerClientSlots` is **not** necessarily firing. Client sockets can be far
  below `max_client_conn`.

## **Likely Causes**

- A transient connect timeout to the leader followed by a client cancel storm
  (the 2026-10-24 shape). The pool never re-establishes a server connection.
- The leader was briefly unreachable from this host only (WireGuard hiccup).
- If **several** hosts are wedged at once (`fleet_wide: true`), it is the leader
  or the mesh, not the poolers. Do not restart poolers fleet-wide.
- **Not a wedge: the app is not running.** An app that never boots opens no
  Ecto pool, so its host's pooler correctly holds 0 connections. On
  2026-10-27 other_app crash-looped in `runtime.exs` on server4 for
  ~5 h; this alert fired and pgbouncer was restarted three times for nothing.
  Since B-2334 the rule only counts a replica whose **app** heartbeat
  (`app_last_heartbeat_at`) is fresh, not just its VM, so this should no longer
  fire for a crashed app. If it does, check first: does the pgbouncer log show
  any `login attempt: db=<db>` from that host's VM IPs? None means no client is
  trying. Read the app's logs (`get_vm_logs`) instead of restarting pgbouncer.

## **Diagnostic Commands**

On the leader (`patronictl -c /etc/patroni/patroni.yml list`), per source host:

```sql
SELECT datname, client_addr, count(*)
FROM pg_stat_activity
WHERE backend_type = 'client backend'
GROUP BY 1, 2 ORDER BY 1, 2;
```

`10.80.N.1` = serverN's pooler, `127.0.0.1` = the leader's own pooler. A host
missing from a database that other hosts hold connections for is the wedge.

On the suspect host:

```bash
journalctl -u pgbouncer --since "-10min" --no-pager \
  | grep -oE "closing because: [a-z_ ]+|pooler error: [a-z_ ()]+" | sort | uniq -c | sort -rn
grep -E "connect timeout|cancel_wait_timeout" /var/log/pgbouncer/pgbouncer.log | head   # onset
```

The `ops_center` DB role must be a member of `pg_read_all_stats`, or the rule
cannot see `client_addr`. It raises `pgbouncer_pool:visibility` when it is
blind. Grant via `infrastructure/playbooks/create-databases.yml`
(`postgresql_monitor_roles`).

## **Remediation**

1. If the converger is `authoritative`, it restarts pgbouncer on the wedged
   host after 5 minutes of confirmed zero, then verifies on the leader that the
   pool holds connections again. Check its decision log on `/drift`.
2. By hand: on **the wedged host only**,

   ```bash
   systemctl restart pgbouncer
   ```

   Every project on that host loses its DB for a few seconds. Peers on other
   hosts keep serving. Re-run the leader query: the host should reappear with
   ≥5 connections per database within seconds, and HAProxy marks it UP within
   about a minute.
3. Do **not** kill backends on the leader. The other hosts' connections are
   healthy and serving.

## **Escalation**

- The converger stops after 3 restarts of the same host without recovery. A
  pooler that comes back wedged needs a human. Check the leader's reachability
  from that host (`psql -h <leader-wg-ip> -p 5432`), the PgBouncer version, and
  the logs around the onset.
- `fleet_wide: true` means investigate the leader (Patroni, `max_connections`,
  locks) and the WireGuard mesh first.
