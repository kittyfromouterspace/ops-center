# DB Capacity Runbook

**Symptom**
`DbConnectionPressure`, `PgBouncerQueueing`, or `DbDiskPressure` alert fires.

**Likely Causes**
1. **Connection pressure:** An application pool has leaked connections, or `max_connections` is too low for the current workload.
2. **PgBouncer queueing:** The pool is saturated — more clients are requesting connections than the pool can serve. Usually a slow query is blocking connections.
3. **Disk pressure:** `/var/lib/postgresql` is filling up with WAL segments, old logs, or a growing database.

**Diagnostic Commands**
```bash
# Check connection utilisation
sudo -u postgres psql -c "SELECT count(*) AS current, (SELECT setting::int FROM pg_settings WHERE name='max_connections') AS max FROM pg_stat_activity;"

# Check PgBouncer pool status
psql -h 127.0.0.1 -p 6432 -U pgbouncer -d pgbouncer -c "SHOW POOLS;"

# Check disk usage on Patroni data directory
df -h /var/lib/postgresql

# Find largest databases
sudo -u postgres psql -c "SELECT datname, pg_size_pretty(pg_database_size(datname)) FROM pg_database ORDER BY pg_database_size(datname) DESC;"
```

**Remediation**

**Remediation — Connection Pressure**
1. Identify which application is holding connections:
   ```sql
   SELECT datname, usename, count(*) FROM pg_stat_activity GROUP BY 1, 2 ORDER BY 3 DESC;
   ```
2. If a single app is the culprit, check for connection leaks in its Ecto pool config.
3. If `max_connections` is genuinely too low (< 50 active with 100 max), increase it in `postgresql.conf` and reload.

**Remediation — PgBouncer Queueing**
1. Check `SHOW POOLS;` for the `cl_waiting` column — which pool is saturated.
2. Increase `default_pool_size` in `/etc/pgbouncer/pgbouncer.ini` and reload PgBouncer.
3. If a specific query is blocking, check `pg_stat_activity` for long-running queries.

**Remediation — PgBouncer CLIENT-SLOT exhaustion (`max_client_conn`)**

> **This is now monitored (B-1004).** `PgBouncerClientSlots` warns at 70% and goes
> critical at 85%, per host, from `host_facts.pgbouncer_client_pct` — so you should
> be reading this *before* the wall, not after. Query it directly with the
> `host_facts` MCP tool (`pgbouncer_clients` / `pgbouncer_max_client_conn` /
> `pgbouncer_client_pct`) rather than SSHing.
>
> The count is taken from OUTSIDE the pooler on purpose — `ss` on the host, never
> a PgBouncer connection — because at the ceiling you cannot open one. A rule
> built on `SHOW POOLS` would go blind exactly when it is needed.
>
> A host reporting **no** `pgbouncer` section (server3, a db_voter) is skipped
> rather than shown at 0%. Absent pooler is not a healthy pooler.

Distinct from pool queueing above, with a different signature and a different fix.
Do not reach for `default_pool_size` — that is the wrong knob for this failure.

*Signature:* apps cannot get a connection at all. `psql` to :6432 returns
`FATAL: no more connections allowed (max_client_conn)`, so `SHOW POOLS;` itself
fails — you cannot diagnose this with the command above. In-VM DB probes peg at
their timeout (example_app reported `db_ok=false`, `db_probe_ms=4000`), `/health`
blocks for seconds, and HAProxy marks the backend DOWN with `L7TOUT` while the
app is otherwise healthy. If both replicas flap together the site serves 503.

*Cause:* a Firecracker VM is killed abruptly on every swap, so its client sockets
are never FIN'd and PgBouncer keeps them `ESTABLISHED` indefinitely. Each deploy
leaks that VM's slots. On 2026-08-08 server4 sat at exactly 1000/1000 with ~796
held by VMs that no longer existed (server5 was at 712/1000 on the same leak).

```bash
# Total client sockets vs the configured ceiling
ss -tn state established '( sport = :6432 )' | tail -n +2 | wc -l
grep -E '^\s*max_client_conn' /etc/pgbouncer/pgbouncer.ini

# Break down by source IP, then cross-reference against LIVE VMs.
# Any IP here that fusebox-ctl does not list is a leaked, dead peer.
ss -tn state established '( sport = :6432 )' | tail -n +2 \
  | awk '{print $4}' | cut -d: -f1 | sort | uniq -c | sort -rn
fusebox-ctl list
```

*Remediation:*
1. `systemctl restart pgbouncer` — drops every client connection on that host,
   including live apps' (they reconnect; expect a brief blip for every project on
   the host). Verify: the socket count falls to the live-VM total, and the app's
   `/health` returns to milliseconds.
2. Surgical alternative that spares live apps — kill only sockets whose peer has
   no running VM: `ss -K state established '( sport = :6432 and dst <DEAD_IP> )'`.
3. Confirm recovery in HAProxy, not just in the app:
   `echo 'show stat' | nc -U /var/run/haproxy.sock | grep '^be_<slug>'` — every
   server line should read `UP` / `L7OK`.

*Durable fix (in Ansible, 2026-08-08):* `roles/pgbouncer` and
`roles/build_host_proxy` now set `tcp_keepidle=300 / tcp_keepintvl=30 /
tcp_keepcnt=3`, so the kernel reaps a dead peer in ~6.5 min instead of the Linux
default ~2h11m. If leaked slots still accumulate after this, the keepalive is not
concluding on the fc-bridge path — escalate to a reaper rather than raising
`max_client_conn`, which only delays the same wall.

**Remediation — Disk Pressure**
1. Clean old WAL: `pg_archivecleanup /var/lib/postgresql/data/pg_wal/ <oldest-needed>`
2. Clean old logs: `rm /var/lib/postgresql/data/log/postgresql-*.log` (older than 7 days)
3. VACUUM large tables to reclaim disk: `VACUUM FULL <table>;` (careful — this locks the table)
4. Extend the disk if budget allows.

**Escalation**
- If connection pressure persists, consider adding connection pooling at the app level (Ecto queue_target).
- If PgBouncer continues queueing during normal load, the pool is undersized — increase it.
- Related backlog: B-054 (resource monitoring), B-055 (resize recommendations).
