# PgWriter Degraded Runbook

**Symptom**
`PgWriterDegraded` alert fires: "PgWriter direct Postgres path degraded: N fallback(s) to HTTP."

**Likely Causes**
1. **PgBouncer routing stale** — `pgbouncer-leader-update` hasn't tracked a Patroni failover, so PgBouncer routes write connections to a standby PostgreSQL (read-only). The PgWriter receives `ERROR 25006: read_only_sql_transaction` and falls back to HTTP.
2. **Build agent DATABASE_URL points at a standby** — if the Patroni primary has moved to the other server and the build agent connects to the local PgBouncer which routes locally, writes hit a standby.
3. **Network partition** — the build agent cannot reach the Patroni primary's PostgreSQL port via WireGuard.

**Diagnostic Commands**
```bash
# Check which node is the Patroni primary
ssh -p 22 root@203.0.113.11 'curl -s http://127.0.0.1:8008/leader | jq .role'
ssh -p 22 root@203.0.113.12 'curl -s http://127.0.0.1:8008/leader | jq .role'

# Check PgBouncer routing
ssh -p 22 root@203.0.113.11 'cat /etc/pgbouncer/databases.ini'
ssh -p 22 root@203.0.113.12 'cat /etc/pgbouncer/databases.ini'

# Check build agent DATABASE_URL
ssh -p 22 root@203.0.113.11 'fusebox-ctl ssh build-agent -- grep DATABASE_URL /etc/app.env'

# Verify connection is writable
ssh -p 22 root@203.0.113.11 'fusebox-ctl ssh build-agent -- psql "<DATABASE_URL>" -c "SELECT pg_is_in_recovery();"'

# Check build agent logs for PgWriter errors
ssh -p 22 root@203.0.113.11 'journalctl -u build-agent --since "10 minutes ago" | grep -i pgwriter'
```

**Remediation**
1. **Least destructive:** Run `pgbouncer-leader-update` on the affected server to regenerate `databases.ini` with the correct leader routing.
2. **If leader-update fails** (standby Patroni API not responding): update the build agent's `DATABASE_URL` to connect directly to the primary via WireGuard:
   ```bash
   # Point to server1 primary: 10.80.1.1:5432
   # Point to server2 primary: 10.80.2.1:5432
   ssh -p 22 root@<host> 'fusebox-ctl ssh build-agent -- \
     sed -i "s|DATABASE_URL=.*|DATABASE_URL=ecto://build_agent_writer:<pass>@10.80.<n>.1:5432/ops_center|" /etc/app.env'
   ```
3. Restart the build agent after changing DATABASE_URL:
   ```bash
   ssh -p 22 root@<host> 'fusebox-ctl ssh build-agent -- /etc/init-extra.sh'
   ```

**Escalation**
- If the alert persists > 15 minutes, check whether the Patroni cluster is healthy (`patronictl list`). A flapping primary may indicate a deeper DCS or network issue.
- If the alert fires during a planed Patroni failover, acknowledge + suppress for the maintenance window.
- Related backlog: B-022 (Direct PostgreSQL writes), B-048 (PgBouncer routing stale).
