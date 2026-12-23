# Host Services Runbook

## Service Overview

These services run on bare metal (not in VMs).

### Public-facing services (must bind 0.0.0.0)

| Service | Port | Listen Address | Purpose |
|---------|------|----------------|---------|
| SSH | 22 | 0.0.0.0 | Remote access |
| HAProxy | 80, 443 | 0.0.0.0 | Reverse proxy / TLS |
| WireGuard | 51820 | 0.0.0.0 | Server mesh VPN |

### Internal services (WireGuard mesh only)

| Service | Port | Listen Address | Purpose | Firewall |
|---------|------|----------------|---------|----------|
| PostgreSQL (Patroni) | 5432 | 127.0.0.1, {wg_ip} | Database | DROP public; ACCEPT 127.0.0.1, WG, bridge |
| PgBouncer | 6432 | 127.0.0.1, 172.20.0.1 | Connection pooling | Internal-only bind |
| pg_replica_proxy | 6433 | fc-bridge gateway | Postgres read-replica endpoint (B-596, Patroni `/replica`-following) | ACCEPT fc-bridge subnets |
| VictoriaLogs insert frontend | 9428 | fc-bridge gateway | Log ingest only (`victorialogs-insert`, select disabled, B-3079) | DROP public; ACCEPT WG, bridge |
| VictoriaLogs store | 9429 | fc-bridge gateway | Log store + select API, HTTP basic auth (`victorialogs`, B-3079) | DROP public; ACCEPT WG, bridge; password is the fence |
| VictoriaLogs (syslog) | 5140 | {wg_ip} | Syslog ingestion | ACCEPT WG only |
| Fusebox | 9090 | bridge IP (firewalled) | VM management (BEAM native) | ACCEPT WG, bridge subnets |

> **Metrics pipeline retired (B-170, 2026-06-13).** VictoriaMetrics (`:8428`),
> vmagent (`:8429`), and node_exporter (`:9100`) are gone — host CPU/mem/disk now
> ride the **fusebox bare-metal heartbeat** (`Fusebox.HostMetrics`: `/proc` +
> `zpool list`) and OpsCenter persists them as per-server `Metric` rows
> (`DiskHigh` + the dashboards source from these). VictoriaLogs (`:9428`/`:5140`)
> is a separate stack and is **unaffected**. Lingering units on the
> not-yet-decommissioned server1/2 are stopped as part of [[B-168]].

### Other services

| Service | Port | Listen Address | Purpose |
|---------|------|----------------|---------|
| EPMD | 4369 | per-VM | Erlang port mapper |
| db-backup (timer) | — | — | Daily database backups (pg_dump + Tarsnap) |
| prebake-images (timer) | — | — | Daily rebuild of pre-baked VM images |

`{wg_ip}` = the host's WireGuard IP (10.80.x.1). All internal services bind to the
WireGuard interface or localhost only — never 0.0.0.0. Firewall DROP rules enforce this
as a second layer of defense.

## HAProxy

```bash
# Check HAProxy config
cat /etc/haproxy/haproxy.cfg
ls /etc/haproxy/services.d/

# View service config for a project
cat /etc/haproxy/services.d/<service>.cfg

# Check HAProxy logs
journalctl -u haproxy --since "10 min ago" --no-pager | tail -50

# Test routing
curl -s -o /dev/null -w "%{http_code}" https://<domain>/

# Check TLS certificate
echo | openssl s_client -connect <domain>:443 -servername <domain> 2>/dev/null | openssl x509 -noout -dates
```

### Access-log header captures (traffic analytics, B-3235)

`ft_https` appends five request headers to every request line as a `{…}`
block, in this order: `Host`, `CF-Connecting-IP`, `CF-IPCountry`, `Referer`,
`User-Agent`. HAProxy escapes `|`, `{`, `}`, `"` and `#` inside a capture as
`#XX`, so the block always splits into five fields:

```
162.158.1.1:4242 [29/Nov/2026:10:06:00.000] ft_https~ be_blog/s4 0/0/1/20/25 200 500 - - --NI 1/1/0/0/0 0/0 {blog.example.org|203.0.113.7|DE|https://www.google.com/|Mozilla/5.0 …} "GET /post/1 HTTP/1.1"
```

- The captures sit **after** the B-2176 `del-header CF-Connecting-IP` rule, so
  the logged client IP is the sanitised one: a client that reaches the origin
  directly and forges the header logs an empty field.
- `OpsCenter.Traffic.LogLine` parses the line (old lines without the block still
  parse). `OpsCenter.Insight.EdgeSignals`' regex reads both shapes unchanged.
- Toggle: `haproxy_traffic_captures` in `roles/haproxy/defaults/main.yml`
  (`false` logs the bare httplog line again). Apply with the haproxy role, one
  host at a time; the play validates with `haproxy -c` before reloading.

```bash
# Is the block on the lines? (expect {host|ip|cc|ref|ua} before the request)
journalctl -u haproxy --since "2 min ago" --no-pager | grep -m3 ' {'
```

### www → apex redirect (fleet rule, 2026-11-30)

`www.<domain>` is never served. Both frontends answer it with a 301 to
`https://<domain>`, keeping path and query: `ft_http` sends it there in one hop
(ACME challenges excepted), and `ft_https` does it right after the header
captures, so the request is still logged with its Host. Apps never see a `www.`
Host, so a project's `domains` list stays apex-only, and LiveView `check_origin`
and tenant lookups need no `www.` entry.

- Both names must resolve to the edge (DNS, usually Cloudflare-proxied).
- **A domain NOT behind Cloudflare also needs a `www.` certificate**, or TLS
  fails before the redirect: HAProxy serves the default
  `ops-center.example.com` cert. Issue it the same way as any runtime domain:
  `OpsCenter.Infrastructure.CertIssuer.issue("www.<domain>")` over rpc
  (2026-11-30: `www.example.com`; `www.fertil.pt` already had one).
- Toggle: `haproxy_www_to_apex` in `roles/haproxy/defaults/main.yml`. Apply
  with the haproxy role one host at a time
  (`deploy-core.yml --tags haproxy -l server4`, then `server5`).
- **The role only writes `haproxy-base.cfg`; fusebox does not re-assemble on
  that alone.** Its 30 s re-author of authored backends skips the assembly when
  no snippet changed. Force one by re-pushing any project's routing, e.g.
  `HAProxyConfigSync.sync_domains(blog)` over rpc (re-assembles every edge,
  keeps all `services.d` snippets). Then check
  `grep -c 'regsub(^www' /etc/haproxy/haproxy.cfg` = 2, and that the
  `acl host_be_` / `backend` counts did not change.
- Before this rule, unrouted `www.` hosts were answered `ft_https/<NOSRV> 503`
  and set off `edge_5xx_burst` (fixed separately: unrouted lines no longer count).

```bash
# Expect 301 → https://blog.example.org/x?y=1 from each edge
curl -sk -o /dev/null -w '%{http_code} %{redirect_url}\n' \
  --resolve www.blog.example.org:443:<edge-ip> 'https://www.blog.example.org/x?y=1'
```

### Traffic rollups (B-3237/B-3239)

ops_center turns these lines into per-project traffic every 5 minutes
(`Jobs.TrafficRollup`, leader-only, minutes 1,6,11,…) and folds/maintains the
tables hourly at :07 (`Jobs.TrafficMaintenance`). Tables: `traffic_5m`
(partitioned by day, 35 d), `traffic_hourly` (by month, 13 months),
`traffic_daily`, `traffic_visitors` (hashed per-day visitor ids, 48 h).

```sql
-- Collection completeness per 5-min bucket (partial = a host failed or truncated)
SELECT bucket, key, requests FROM traffic_5m
 WHERE project_slug = '_fleet' AND kind = 'run' ORDER BY bucket DESC LIMIT 12;

-- Rows stranded in a DEFAULT partition (should be 0; >0 = a partition was missing)
SELECT count(*) FROM traffic_5m_default;
SELECT count(*) FROM traffic_hourly_default;
```

- **Buckets keep coming back `partial`:** the ops_center log line
  `Traffic.Collector: partial window … errors=… truncated=…` names the host and
  reason. An error is a VictoriaLogs select problem on that host (`:9429`
  auth/port, B-3079); `truncated` means more than 20,000 lines in 5 minutes.
- **Rows in a DEFAULT partition:** the partition for that range was missing
  when they arrived, and it now cannot be created while those rows sit in the
  default (`TrafficMaintenance` logs the failure). Move them in one
  transaction, per stranded day (here 2026-11-29):

  ```sql
  BEGIN;
  CREATE TEMP TABLE stranded AS SELECT * FROM traffic_5m_default;
  DELETE FROM traffic_5m_default;
  CREATE TABLE IF NOT EXISTS traffic_5m_p20261129 PARTITION OF traffic_5m
    FOR VALUES FROM ('2026-11-29 00:00:00+00') TO ('2026-11-30 00:00:00+00');
  INSERT INTO traffic_5m SELECT * FROM stranded;
  COMMIT;
  ```
- No raw IPs or User-Agents are stored in Postgres; the 30-day VictoriaLogs
  retention of the raw lines is unchanged.

### Private app metrics (B-3252)

Apps PUSH metrics (BEAM basics + their own business numbers) to
`POST /api/internal/metrics` via ops_center_runtime's `MetricsPusher`; no app
serves `/metrics` (the edge denies it too, `haproxy_edge_denied_paths`).
ops_center accepts a push **only** with a runtime capability grant and stores
it under the grant's project/server/placement (`app_metrics`, partitioned by
day, 35 days). Shown on the mission page's METRICS tab.

- **A project shows "No metrics received":** either it runs a ops_center_runtime
  without `MetricsPusher`, or it is not on capability grants yet. The app logs
  `[metrics] OpsCenter refused the push (403): grant_required` once and retries
  hourly — switch the project to `CAPABILITY_GRANTS=enabled` (B-3250).
- **`422` in the app log:** a collector produced an invalid metric; the reason
  names the metric index and rule. The whole push is dropped until it is fixed.
- **`opscenter_collector_errors{collector=…}` on the METRICS tab:** that collector
  raised or exceeded its 5 s timeout on the last push; the others still report.

### Frozen assembler (duplicate backends → silent stale routing)

`Fusebox.HAProxy.assemble_config/2` concatenates every snippet in `services.d/`. If two
snippets declare the same `backend be_<slug>` (e.g. a legacy `<slug>.cfg` left alongside the
per-server `<slug>-server1.cfg`), `haproxy -c` rejects the assembled config and the reload is
**skipped** — HAProxy keeps the last-good `haproxy.cfg` and every later `register_service` update
never reaches the loaded config. Symptom: a project redeploys to a new VM IP but the edge keeps
503ing on the old IP (2026-06-03, ~2.5h across all projects).

B-068 hardened this three ways: the assembler de-dups by backend name (richest block wins),
`register_service/1` prunes superseded same-backend snippets on write, and a validation failure
now emits `[:fusebox, :haproxy, :validate_failed]` telemetry + an explicit error log naming the
duplicate backends instead of failing silently.

```bash
# Did the assembler freeze? Look for the explicit error (names the duplicates).
journalctl -u fusebox --since "30 min ago" --no-pager | grep -i "validation failed"

# Find duplicate backend declarations across snippets by hand.
grep -rh '^backend ' /etc/haproxy/services.d/ | sort | uniq -d

# Force a clean re-assemble after removing cruft (pruning is automatic on next register).
fusebox-ctl eval 'Fusebox.HAProxy.assemble_and_reload()'
```

### Cross-Server Failover

Each HAProxy instance routes to healthy backends on **both** servers. If the local VM is down, traffic fails over to the peer server's VM via WireGuard DNAT.

**How it works**:
- Each service config in `/etc/haproxy/services.d/` has two backends: local VM + peer via WireGuard DNAT
- HAProxy health-checks each backend every 5s (timeout 3s)
- Unhealthy backends are automatically removed from rotation
- DNAT rules on each server forward WireGuard ports to local VMs (e.g., `10.80.1.1:4020 -> 172.20.0.20:4000`)

**DNAT port mapping** (same on both servers, different WireGuard IPs):
- ops_center: 4012
- blog_app: 4020
- app_c: 4021
- example_app: 4022

```bash
# Verify DNAT rules are active
iptables -t nat -L PREROUTING -n | grep DNAT

# Test cross-server routing from server1 to server2's VM
curl -s -o /dev/null -w "%{http_code}" http://10.80.2.1:4020/health

# Check HAProxy service config for multi-backend
cat /etc/haproxy/services.d/blog_app-server1.cfg

# Regenerate a service config via Fusebox
fusebox-ctl eval 'Fusebox.HAProxy.register_service(%{
  id: "blog_app-server1", name: "blog_app",
  servers: ["http://172.20.0.20:4000", "http://10.80.2.1:4020"],
  domains: ["blog.example.org", "example.com"], tls: false, entrypoints: ["web"],
  health_check: %{path: "/health", interval: "5s", timeout: "3s"}
})'

# Redeploy DNAT rules (Ansible)
cd infrastructure && ansible-playbook playbooks/site.yml --tags firewall -l servers -i inventories/production/hosts.yml
```

### ACME Certificates (authority model + Fusebox distribution)

Round-robin DNS + Let's Encrypt **multi-perspective validation** means a single
host must answer every HTTP-01 challenge (issuing from one host fails because a
secondary validation perspective hits the other server's empty `:8888`).

The design (`infrastructure/roles/haproxy/`, as of 2026-06-04):

- **One ACME authority** (`haproxy_acme_authority`, default `server4` —
  moved from `server1` on 2026-06-13 for the server-refresh cutover; server1 is
  being decommissioned, B-168) runs `certbot` standalone on `:8888` and
  issues/renews **every** domain. Renewal cron (`certbot-renew`, 03:30) exists
  only on the authority. To move the authority: transfer `/etc/letsencrypt`
  (accounts + renewal confs) to the new host, flip `haproxy_acme_authority`,
  re-run the `haproxy` role (`deploy-core.yml --tags haproxy`), trigger
  `Fusebox.HAProxy.assemble_and_reload()` on every box so the new `be_certbot`
  target takes effect, then validate with
  `certbot renew --cert-name ops-center.example.com --dry-run` on the new authority.
- **The peer forwards challenges to the authority.** Its HAProxy `be_certbot`
  backend points at `<authority-wg-ip>:8888` over WireGuard (nftables allows
  `wg0 → :8888`). So whichever server a validation perspective hits, the
  authority's standalone answers.
- **Issued certs are distributed via Fusebox**, not rsync/SSH. The certbot
  deploy hook (`/usr/local/bin/certbot-haproxy-deploy`) writes the local
  `/etc/haproxy/certs/<domain>.pem`, reloads local HAProxy, then calls
  `Fusebox.HAProxy.distribute_cert/1` which streams the pem to peer fusebox
  nodes over the BEAM cluster and reloads their HAProxy. (The old
  `haproxy-cert-sync` rsync + its crons were retired — the inter-host root SSH
  it relied on had rotted, silently leaving every cert stale.)

```bash
# Which certs certbot manages + expiry (run on the authority, server4)
certbot certificates

# Renewal cron (authority only)
crontab -l | grep certbot-renew

# Distribution / renewal log
journalctl -t certbot-haproxy --since "1 day ago" --no-pager

# Live cert each origin serves (bypasses Cloudflare for CF-fronted domains)
for ip in 203.0.113.11 203.0.113.12; do
  echo | openssl s_client -servername <domain> -connect $ip:443 2>/dev/null \
    | openssl x509 -noout -enddate
done

# Manually (re)issue + distribute a domain (on the authority)
certbot certonly --standalone --http-01-port 8888 --keep-until-expiring \
  --key-type ecdsa --deploy-hook /usr/local/bin/certbot-haproxy-deploy -d <domain>

# Manually re-distribute an already-issued cert to peers (on the authority)
fusebox-ctl eval "IO.inspect(Fusebox.HAProxy.distribute_cert(\"<domain>\"))"
```

**Notes / gotchas:**
- Only `ops-center.example.com` resolves straight to the servers; `blog.example.org`,
  `app.example.com`, etc. sit behind Cloudflare, so a stale *origin* cert is hidden
  behind the CF edge — check the origin directly (the openssl loop above), not
  just the browser.
- The certonly task covers each project's **primary** `domain`; extra `domains`
  (e.g. `example.com`) and CF-only subdomains are best-effort / not auto-issued.
- `distribute_cert` needs the certs dir group-writable by fusebox (`0770`);
  `0750` causes `{:remote_write_failed, :eacces}`.
- **Default fallback cert (B-338).** The `:443` bind loads the certs *directory*;
  an SNI matching no cert gets the **explicit default** — `haproxy_default_cert`
  (`ops-center.example.com.pem`), pinned as the first `crt` in the bind. Before B-338
  the default was whatever sorted first alphabetically (`api.cafemanager.ai.pem`),
  so any unmatched host (e.g. `api.app.example.com`, which has no origin ACL) leaked
  an unrelated project's cert. The default cert **must exist** under
  `/etc/haproxy/certs/` on every HAProxy host or the config won't validate — a
  failed reload keeps the running instance (graceful), but a cold start would
  fail; `ops-center.example.com` is always present (control plane). Check the default:
  `echo | openssl s_client -connect <origin-ip>:443 -servername no-such-host.invalid 2>/dev/null | openssl x509 -noout -subject`
  → should show `ops-center.example.com`.

Managed by: `infrastructure/roles/haproxy/` + `Fusebox.HAProxy.distribute_cert/1`

## PostgreSQL / Patroni

```bash
# Check Patroni cluster status
patronictl list

# Connect to database
psql -h 127.0.0.1 -U ops_center -d ops_center

# Check via PgBouncer
psql -h 127.0.0.1 -p 6432 -U ops_center -d ops_center

# PgBouncer stats
psql -h 127.0.0.1 -p 6432 -U pgbouncer -d pgbouncer -c "SHOW POOLS"
psql -h 127.0.0.1 -p 6432 -U pgbouncer -d pgbouncer -c "SHOW STATS"

# Check replication status
psql -h 127.0.0.1 -U postgres -c "SELECT * FROM pg_stat_replication"
```

### Is each host's PgBouncer actually connected? (B-2252)

`SHOW POOLS` needs the admin credentials and a working pooler, and is the
least available view in an incident. Ask the **leader** instead which host's
pooler holds connections for which database:

```sql
SELECT datname, client_addr, count(*) FROM pg_stat_activity
WHERE backend_type = 'client backend' GROUP BY 1, 2 ORDER BY 1, 2;
```

`10.80.N.1` = serverN's pooler, `127.0.0.1` = the leader's own. A host that runs
a project's VMs but is **missing** from that database, while other hosts hold
connections for it, has a wedged pool. Fix it with `systemctl restart pgbouncer`
on that host. `Rules.PgBouncerPoolWedged` + `Convergers.PgBouncerPool` automate
this (runbook `pgbouncer-pool-wedged.md`). The `ops_center` role needs
`pg_read_all_stats` to see `client_addr` (create-databases.yml).

### PgBouncer comes from PGDG, latest (B-2252)

Every pooler host (compute **and** build hosts) installs `pgbouncer` from PGDG
via `roles/pgbouncer`, at `state: latest`. The build hosts used to get Ubuntu's
archive build (1.25.1) because only the compute hosts ran `roles/postgresql`,
which is what added the repo. Upgrade by hand, one host at a time (a few-second
DB blip for that host's projects):

```bash
DEBIAN_FRONTEND=noninteractive apt-get install -y --only-upgrade \
  -o Dpkg::Options::=--force-confold pgbouncer   # keep our managed pgbouncer.ini
rm -f /etc/pgbouncer/pgbouncer.ini.dpkg-dist
```

The package restarts the service. Then confirm the host reappears in the leader
query above.

### Patroni is an apt package, not a pip install (B-1499)

Patroni comes from **PGDG** (`apt.postgresql.org`) — the same repo as PostgreSQL
itself — as the `patroni` + `python3-pysyncobj` packages, at `/usr/bin/patroni`.
It used to be `pip install patroni[raft] psycopg2-binary --break-system-packages`
at `/usr/local/bin/patroni`.

The move was driven by a security alert with no reachable remedy: `python3-pip`
was on the DB hosts **only** to run that one install, and python-pip is what
USN-8344-1/2/3 (CVE-2025-66471) fires on. Its fix ships only through Ubuntu Pro
ESM, so `apt upgrade` could never install it — the only way to clear the finding
was to stop needing pip. PGDG also ships a newer Patroni (4.1.5 vs the 4.1.3 pip
left us on) and keeps it patched, and its `python3-psycopg2` dependency retires
the pip `psycopg2-binary` wheel, which statically bundled its own libpq and was
a second CVE surface no host package scan could see.

`/etc/systemd/system/patroni.service` (ours, from the role template) takes
precedence over the deb's `/usr/lib/systemd/system/patroni.service`, so the deb's
unit is inert — but note the deb's postinst *does* enable and start
`patroni.service`, which is why the role renders `/etc/patroni/patroni.yml`
**before** installing the package.

**One-time migration on a host still running the pip install.** This restarts
Patroni, so do it one node at a time, and never on the leader first:

```bash
# 0. On the LEADER, confirm the cluster is healthy and note who leads.
patronictl -c /etc/patroni/patroni.yml list

# 1. Roll the REPLICAS first (server3, then whichever of server4/5 is not leader).
ansible-playbook playbooks/apply-patroni.yml -l server3
patronictl -c /etc/patroni/patroni.yml list   # expect: back to streaming, 0 lag

# 2. Switch the leader onto an already-migrated node, THEN roll the old leader.
patronictl -c /etc/patroni/patroni.yml switchover --candidate <migrated-node>
ansible-playbook playbooks/apply-patroni.yml -l <old-leader>
```

Verify per node — the binary path is the tell:

```bash
systemctl show patroni -p ExecStart | grep -o '/usr[^ ]*patroni'   # → /usr/bin/patroni
patroni --version                                                   # → 4.1.5
dpkg -l patroni python3-pysyncobj | tail -2
test -e /usr/local/bin/patroni && echo "pip install still present" || echo "pip install gone"
dpkg -l python3-pip 2>/dev/null | grep -q '^ii' && echo "pip STILL INSTALLED" || echo "pip removed"
```

The role removes the old pip stack only *after* `meta: flush_handlers` has
restarted the service onto `/usr/bin/patroni`. That ordering is load-bearing:
CPython imports lazily, so deleting `dist-packages` under a live Patroni can
crash it on the next not-yet-imported module — on the node holding the leader.

### pg_replica_proxy — site-aware read-replica endpoint (:6433, B-596 + B-1910)

A standalone HAProxy instance (`roles/pg_replica_proxy`, systemd unit
`pg-replica-proxy.service`, config `/etc/haproxy/pg-replica-proxy.cfg`) that
exposes a **Patroni-following, site-aware read** Postgres endpoint on the
fc-bridge gateway `:6433`, separate from PgBouncer (`:6432`, leader) and the
compute `haproxy` / `build_host_proxy` instances. A project opts in with
`project.config["enable_read_replica"] = true`; EnvBuilder then emits
`REPLICA_DATABASE_URL` (`pb_ip:6433`) and the app routes lag-tolerant reads
there. example_app was the first consumer; other_app followed (B-1915).

**Site-awareness (B-1910).** Each host's proxy reads its own `site:` host var
(`inventories/production/hosts.yml`: `de`/`fi`) and renders IN-SITE Patroni
members as primary `server` lines and cross-site members as HAProxy `backup`
(used only when no in-site member is healthy). So server4 (DE) serves reads
from the DE leader, server5 (FI) from the FI replica, and **no read crosses the
DE↔FI WAN** unless a whole site has no eligible node.

The health check is Patroni REST `GET /read-only?lag=16MB` (was `/replica`
before B-1910): 200 on a running leader AND on a streaming replica within the
lag bound; a lagging replica (> `pg_replica_proxy_max_lag`, default `16MB`)
drops out. On the leader's site the leader serves reads when no in-site replica
is healthy — acceptable because it is in-site (the pre-B-1910 prohibition on
`/read-only` existed precisely because it was not site-scoped).

```bash
# Which nodes are UP in the replica pool (via the instance's own stats socket)
# and whether each is a primary or a `backup`:
echo "show servers state pg_replica" | nc -U /run/pg-replica-proxy.sock
echo "show stat" | nc -U /run/pg-replica-proxy.sock | awk -F, '/pg_replica/{print $2,$18,$36}'
systemctl status pg-replica-proxy

# Patroni health semantics the backend health-checks (option httpchk GET /read-only?lag=16MB):
#   leader              → /read-only 200 (in-site primary on the leader's host)
#   LB-eligible replica → /read-only 200 (in-site primary in its own site)
#   noloadbalance node  → /read-only 503 (server3 — see caveat)
for ip in 10.80.5.1 10.80.4.1 10.80.3.1; do echo -n "$ip /read-only: "; curl -s -o /dev/null -w '%{http_code}\n' "http://$ip:8008/read-only?lag=16MB"; done
```

> **server3 caveat.** server3 (db_voter, Tarsnap backup host) carries the Patroni
> `noloadbalance` tag → returns **503 on `/replica` AND `/read-only`**, so it is
> listed in the backend but stays permanently DOWN and serves no reads. To add it
> as a dedicated read node, remove its `nofailover`/`noloadbalance` tags via
> `patronictl edit-config` (a deliberate decision — it competes with backup I/O).


### Build-host PgBouncer (:6432 on server6, B-593)

The build host (server6) is not a Patroni/compute node, so it has no local
Postgres or the compute `pgbouncer` role. B-593 gives it a **local PgBouncer**
(added to `roles/build_host_proxy`) so build/parse app pools multiplex instead of
opening real leader connections 1:1 (the B-512 trap that capped the pool at 25):

```
build VM → 172.20.6.1:6432 (PgBouncer, txn mode)
        → 127.0.0.1:6543 (build_host_proxy HAProxy, /leader-following)
        → current Patroni leader :5432
```

`databases.ini` is **static** (`→ 127.0.0.1:6543`): the HAProxy layer follows
failover, so — unlike the compute PgBouncer — server6 has **no leader-update
callback/timer**. Checks:

```bash
systemctl is-active pgbouncer haproxy                 # both active on server6
ss -tlnp | grep -E '172.20.6.1:6432|127.0.0.1:6543' # PgBouncer + internal HAProxy
# end-to-end: connect through PgBouncer to the leader
PGPASSWORD=$(grep -oP '"example_app" "\K[^"]+' /etc/pgbouncer/userlist.txt) \
  psql -h 172.20.6.1 -p 6432 -U example_app -d example_app -tAc 'select inet_server_addr(), pg_is_in_recovery()'
```

> **Password-rotation gotcha.** server6's `userlist.txt` is generated from **vault
> plaintext** (`postgresql_users`), NOT synced from `pg_authid` like the compute
> PgBouncer (server6 has no local Postgres). So a DB-password rotation does **not**
> self-heal here — you must **re-run the `build_host_proxy` role on server6**
> (`ansible-playbook playbooks/site.yml --limit server6 --tags build-host-proxy`)
> to refresh the verifier, or build/parse DB auth will fail.

> **Deploy note.** The `build_host_proxy` run is long; do not run it in a short
> (≤2 min) foreground shell — a timeout mid-play can leave `:6432` unbound
> (HAProxy vacated it for `:6543` before PgBouncer started). Run it backgrounded,
> and if `:6432` is dead, `systemctl restart pgbouncer` on server6 loads the
> already-deployed config.

### Cluster timezone (UTC) — heartbeat-age triage (B-071, 2026-06-04)

The cluster runs in **UTC** (`timezone: UTC` in `bootstrap.dcs.postgresql.parameters`,
`patroni.yml.j2`). Verify with `SHOW timezone;` — it must print `UTC` on both nodes.

Why this matters: app timestamps (`last_heartbeat_at`, `last_apply_attempted_at`, swap
times, …) are stored as `timestamp without time zone` holding **UTC** wall-clock (Ecto
`:utc_datetime_usec`). The bare-metal hosts' OS timezone is Europe/Berlin (UTC+2). If a
psql session is **not** in UTC, an ad-hoc age query silently coerces `now()` to local
time and reports a **constant +7200 s** offset on perfectly fresh rows. On 2026-06-03 this
made every replica look ~2 h stale during incident triage even though heartbeats were
landing every few seconds (the app itself was never affected — all Elixir age checks use
`DateTime.utc_now/0` against the UTC value). Root-caused as B-071; fixed by running the
cluster in UTC so `now() - <ts>` is correct in any session.

```bash
# Correct heartbeat-age triage (now correct by default; UTC-explicit form is
# the belt-and-suspenders version that works even from a non-UTC session, e.g.
# a raw `sudo -u postgres psql` before this config rolled out):
psql -h 127.0.0.1 -U ops_center -d ops_center -c "
  SELECT p.slug, s.name AS server, r.health,
         EXTRACT(EPOCH FROM (now() - (r.last_heartbeat_at AT TIME ZONE 'UTC')))::int AS age_s
  FROM replica_states r
  JOIN projects p ON p.id = r.project_id
  JOIN servers  s ON s.id = r.server_id
  ORDER BY age_s DESC;"
# Healthy nodes at the ~10s heartbeat cadence should show single-digit age_s.
# A uniform offset (all rows ~7200) means the session is not in UTC, NOT that
# heartbeats stopped — check `SHOW timezone;` first.
```

`timezone` is a **reloadable** parameter — applying it needs only a Patroni reload, no
restart: `patronictl -c /etc/patroni/patroni.yml edit-config --pg timezone=UTC --force`.

### Query-load visibility — pg_stat_statements (2026-07-14)

`pg_stat_statements` is loaded cluster-wide (`shared_preload_libraries` in
`bootstrap.dcs.postgresql.parameters`, `patroni.yml.j2`) to answer *"what actually loads
the leader"* — the empirical top queries by total/mean exec time + call counts. All
example_app DB traffic funnels to the single leader (no read-replica routing yet, B-596), so
this is the tool for pinning DB capacity/contention (B-593). Stats are cluster-wide; the
`pg_stat_statements` **view** is exposed per-DB via `CREATE EXTENSION` (done in `example_app`
+ `ops_center`).

```bash
# Top queries by total time on a DB (run on any node; leader has the live load):
sudo -u postgres psql -d example_app -P pager=off -A -F '|' <<'SQL'
SELECT left(query,80) AS query, calls,
       round(total_exec_time::numeric,0) AS total_ms,
       round(mean_exec_time::numeric,1)  AS mean_ms,
       rows
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
ORDER BY total_exec_time DESC LIMIT 20;
SQL

# Reset the counters (e.g. before/after a change window):
sudo -u postgres psql -d example_app -c "SELECT pg_stat_statements_reset()"
```

> **`shared_preload_libraries` is NOT reloadable** (contrast `timezone` above): adding/removing
> a preloaded library needs a full **rolling restart**. The safe procedure (used 2026-07-14):
> `patronictl edit-config --force -p shared_preload_libraries=... -p pg_stat_statements.max=10000
> -p pg_stat_statements.track=top` to stage it (marks every member `Pending restart`, no restart
> yet), then `patronictl restart ops_infra <member> --force` **replicas first (server3, server4),
> leader (server5) LAST** — validating the config loads on a replica before ever touching the
> leader. The leader restart is an in-place ~10 s write blip (no failover; leadership + timeline
> preserved); apps reconnect via PgBouncer/proxy retry. Verify `patronictl list` shows no
> `Pending restart` and all members `streaming` lag 0 between each step.

### Leader self-demote under load (B-098, 2026-06-06)

**Signature** (server2 Patroni journal, the *current leader* logging it about itself):

```
INFO: demoted self because DCS is not accessible and I was a leader
… Loop time exceeded, rescheduling immediately.
… Could not determine leader from Patroni cluster info
… database system was shut down → entering standby mode
… promoted self to leader because I had the session lock   (~10s later)
… database system is ready to accept connections
```

If the same node is leader **before and after**, this was **not a failover** — it was a
**false self-demote**: a transient host CPU/network spike delayed the Raft heartbeat past
the DCS `ttl`, so the leader voluntarily went read-only for ~10–13s, then re-promoted.
During that window apps see `FATAL 08P01 … the database system is shutting down` and
return 500s. ops-center's Oban survives it (elects via distributed Erlang, not the DB —
B-088); user request paths do not.

**Root cause:** the DCS is Patroni's **built-in 2-node Raft** over WireGuard. A 2-node
ring has **no quorum tolerance** — refreshing the leader lock needs both members within
the timeouts, so any load/network jitter on the shared path can demote. On 2026-06-06 the
amplifier was the B-097 fusebox restart loop + B-094 indexing storm driving server1 to
load ~24/8 cores.

**Stopgap (shipped B-098):** widened `bootstrap.dcs` in `patroni.yml.j2` from
`ttl:30/loop_wait:10/retry_timeout:10` (which sat exactly at Patroni's
`ttl >= loop_wait + 2*retry_timeout` floor → zero jitter headroom) to
`ttl:90/loop_wait:10/retry_timeout:30` (`10 + 2*30 = 70 <= 90` → ~90s of DCS-jitter
tolerance before a demote). Overridable via `patroni_dcs_ttl` / `patroni_dcs_loop_wait` /
`patroni_dcs_retry_timeout`. These are **reloadable** — apply live without a restart:

```bash
patronictl -c /etc/patroni/patroni.yml edit-config \
  --set ttl=90 --set loop_wait=10 --set retry_timeout=30 --force
patronictl -c /etc/patroni/patroni.yml show-config | grep -E 'ttl|loop_wait|retry_timeout'
```

Trade-off: a **real** node failure now fails over in up to ~`ttl` (90s) instead of ~30s.
Acceptable — a node actually dying is rare; the false-demote-under-load is the recurring
production pain. **Writes go to the current leader** (during the incident `psql` on
server1 was read-only because server1 is the streaming replica; the leader was server2 /
`10.80.2.1`).

**Structural fix (still owed, B-098 §2):** give the DCS real quorum — a 3rd Raft
voter/witness or move to etcd with a witness — plus isolate the DCS heartbeat from host
CPU starvation (B-100 control-plane slice). Only that makes the demote *impossible* under
a one-member/link blip; the widened timeouts only make it *unlikely*.

### Major version upgrade (PG 16 → 17 + PostGIS) — B-230

A coordinated maintenance window (~30–60 min) that blips **every** app's DB
(ops_center included). Sequence it when **no deploy is in-flight** and keep the
out-of-band deadman live (server3 → Discord, B-118). The cluster is tiny
(~2.36 GB), so `pg_upgrade --link` on the leader is near-instant and a replica
reinit is the ~90 s clone (proven on server4, 2026-06-15).

**Ansible (already landed, B-230):** `postgresql_version: 17` (group_vars), the
role installs `postgresql-17` + `-contrib` + `-pgvector` + `-repack` +
`-postgis-3` on all three PG nodes, Patroni `data_dir`/`bin_dir` follow the
version, and the Falco whitelist follows `postgresql_version`. A *fresh* node
now provisions straight to 17 + PostGIS; the steps below upgrade the *existing*
16 cluster in place.

> **✅ HISTORICAL — the window closed 2026-06-16.** The DANGER note below applied
> only *between* the B-230 commit and the upgrade window. The cluster has run 17
> since then (`patronictl list`: `ops_infra`, server5 leader, server3 + server4
> streaming), and applying the `patroni` role is now the normal, safe operation.
> Kept for the narrative, not as live instruction.
>
> **The hazard that outlived it was the mirror image** (B-1503, found 2026-09-11).
> Six playbooks — `apply-patroni`, `setup-patroni-replica`, `bringup-new-server-pg`,
> `bringup-new-server-services`, and the two break-glass ones,
> `fix-patroni-cluster` and `clean-and-reinit-patroni` — each carried
> `postgresql_version: 16` in their own play-level `vars:` block. A play `vars:`
> entry **overrides inventory group_vars and `vars_files`**, so those playbooks
> rendered a PG**16** `data_dir`/`bin_dir` onto the PG17 cluster while the
> inventory plainly said 17. Worst case was an operator reaching for
> `fix-patroni-cluster.yml` *during* a Patroni incident and making it worse. All
> six were fixed by deleting the line; the fleet major now comes from inventory
> group_vars alone. If you add a PG playbook: **never set `postgresql_version` in
> a play.** Verify with
> `ansible-playbook playbooks/apply-patroni.yml -l server3 --check --diff` —
> a correct tree shows **no** `data_dir`/`bin_dir` change.

> **⚠ DANGER — do NOT apply the `patroni` role to the running 16 cluster.** Since
> `postgresql_version` is now 17, `patroni.yml.j2` templates `data_dir`/`bin_dir`
> to `/var/lib/postgresql/17/main` + `/usr/lib/postgresql/17/bin`. Pushing that
> to a 16 node and restarting Patroni points it at a nonexistent 17 data dir →
> the node won't start. A routine full-site `ansible-playbook` run will do this.
> **Until the window:** apply the `postgresql` role's *package* task only
> (additive — installs 17 binaries alongside 16, safe); the `patroni` role is
> re-applied per-node only in steps 3–4, after `pg_upgrade` has built the 17
> data dir. Tag/limit accordingly; never run the bare site play against the PG
> hosts between this commit and the window.

> **⚠ THE TRAP THAT BIT US (2026-06-16, the actual run).** `pg_upgrade`
> generates a **new database system identifier**. Patroni stores the *old*
> sysid as the DCS `initialize` key (visible as the cluster id in `patronictl
> list` — `Cluster: ops_infra (<sysid>)`), and **refuses to start the upgraded
> leader with a "system ID mismatch"**. The naïve "repoint to 17, start leader,
> resume" does NOT work. You must rewrite the DCS `initialize` key to the new
> sysid. With this cluster's **raft** DCS (no `patronictl` command sets the key),
> the proven way is to bring the leader up as a **temporary single-node raft**
> (empty `partner_addrs` + wiped raft state) so Patroni adopts the upgraded data
> dir and writes the *new* sysid as `initialize`, then re-form the 3-node raft.
> Single-node-first is also a **safety requirement**: if you instead wipe raft on
> all three and start them together, the two *empty* replicas can form a 2/3
> majority, win the init-lock, and `initdb` a fresh **empty** primary — silent
> total data loss. The leader (longest raft log) must be in the quorum first.

The procedure below is the **proven 2026-06-16 sequence** (server5 leader; raft
DCS at `/var/lib/patroni/raft`; PGDATA = ZFS `rpool/postgres` @ `/var/lib/
postgresql`, so 16 and 17 dirs share the dataset and `--link` hardlinks are
valid):

```sh
# 0. PRE-FLIGHT (no window, zero downtime). Install 17 binaries on ALL 3 nodes.
#    Direct apt is simplest + additive (no service touch, no patroni retemplate);
#    it is exactly the postgresql role's package task. Do NOT run the patroni role
#    yet (it would retemplate the RUNNING 16 cluster to /17 paths — see DANGER).
for h in server5 server4 server3; do ssh $h 'DEBIAN_FRONTEND=noninteractive \
  apt-get install -y postgresql-17 postgresql-contrib-17 postgresql-17-pgvector \
  postgresql-17-repack postgresql-17-postgis-3 python3-psycopg2'; done
#    apt auto-creates a Debian 17 cluster — but with data-CHECKSUMS OFF, while the
#    16 cluster has them ON (pg_controldata | grep checksum). pg_upgrade rejects a
#    checksum mismatch. On the LEADER, drop it and re-init the 17 target to MATCH
#    the running 16 (encoding/locale from: select pg_encoding_to_char(encoding),
#    datcollate, datctype from pg_database where datname='template0';):
ssh server5 'pg_dropcluster 17 main --stop; sudo -u postgres \
  /usr/lib/postgresql/17/bin/initdb -D /var/lib/postgresql/17/main \
  --data-checksums --encoding=UTF8 --locale=en_US.UTF-8'
ssh server4 'pg_dropcluster 17 main --stop'   # replicas: just drop; reinit clones
ssh server3 'pg_dropcluster 17 main --stop'   # their datadir from the 17 leader
#    Snapshot the leader's PGDATA pool for rollback (16 dir survives under --link
#    only until a 17 checkpoint mutates shared pages — B-183/B-185):
ssh server5 'zfs snapshot rpool/postgres@pre-pg17'

# 1. Pause + stop Patroni everywhere. ⚠ In PAUSE mode `systemctl stop patroni`
#    LEAVES PostgreSQL RUNNING — stop PG16 by hand or pg_upgrade fails on a live
#    old server (pg_upgrade --check is fine against a live server; the real run
#    is not).
ssh server5 'patronictl -c /etc/patroni/patroni.yml pause ops_infra'
for h in server3 server4 server5; do ssh $h 'systemctl stop patroni'; done
for h in server3 server4 server5; do ssh $h 'sudo -u postgres \
  /usr/lib/postgresql/16/bin/pg_ctl -D /var/lib/postgresql/16/main -m fast stop'; done

# 2. Upgrade the LEADER in place (server5). Run --check first (read-only).
ssh server5 'cd /var/lib/postgresql && sudo -u postgres \
  /usr/lib/postgresql/17/bin/pg_upgrade --link \
  --old-bindir /usr/lib/postgresql/16/bin --new-bindir /usr/lib/postgresql/17/bin \
  --old-datadir /var/lib/postgresql/16/main --new-datadir /var/lib/postgresql/17/main \
  --check'   # drop --check to execute

# 3. SYSID FIX — bring the leader up as a TEMPORARY single-node raft so it writes
#    the NEW sysid as the DCS initialize key (see the DANGER box above).
ssh server5 '
  cp /etc/patroni/patroni.yml /etc/patroni/patroni.yml.bak-pg16
  sed -i "s#16/main#17/main#g; s#16/bin#17/bin#g" /etc/patroni/patroni.yml
  sed -i "s#^  partner_addrs:#  partner_addrs: []#" /etc/patroni/patroni.yml
  sed -i "/^    - \"10.80.4.1:5010\"/d; /^    - \"10.80.3.1:5010\"/d" /etc/patroni/patroni.yml
  mv /var/lib/patroni/raft /var/lib/patroni/raft.bak-pg16
  mkdir -p /var/lib/patroni/raft && chown postgres:postgres /var/lib/patroni/raft
  systemctl start patroni'
#    Within seconds: "promoted self to leader by acquiring session lock". Verify
#    leader writable + new sysid (cluster id in list changes), then analyze
#    (pg_upgrade does NOT transfer optimizer stats):
ssh server5 'patronictl -c /etc/patroni/patroni.yml list   # Leader/running, new id
  sudo -u postgres psql -At -c "select pg_is_in_recovery(), version();"
  sudo -u postgres /usr/lib/postgresql/17/bin/vacuumdb --all --analyze-in-stages'

# 4. RE-FORM the 3-node raft + auto-clone replicas. Restore the leader's full
#    config (regen from the .bak with 17 paths = original 3-member partner_addrs),
#    repoint + wipe-raft + empty-datadir the replicas, then restart the LEADER
#    FIRST (keeps it in quorum) and start the replicas right after. Patroni clones
#    them via pg_basebackup automatically — no `reinit` needed.
ssh server5 'sed "s#16/main#17/main#g; s#16/bin#17/bin#g" \
  /etc/patroni/patroni.yml.bak-pg16 > /etc/patroni/patroni.yml'
for h in server4 server3; do ssh $h '
  cp /etc/patroni/patroni.yml /etc/patroni/patroni.yml.bak-pg16
  sed -i "s#16/main#17/main#g; s#16/bin#17/bin#g" /etc/patroni/patroni.yml
  mv /var/lib/patroni/raft /var/lib/patroni/raft.bak-pg16
  mkdir -p /var/lib/patroni/raft && chown postgres:postgres /var/lib/patroni/raft'; done
ssh server5 'systemctl restart patroni'        # leader rejoins 3-member quorum
ssh server4 'systemctl start patroni'          # within ttl(90s) of the restart
ssh server3 'systemctl start patroni'          # → both "creating replica"→streaming

# 5. VERIFY: all three on 17, 0 lag, TL bumped, NOT paused (the raft wipe drops
#    the pause flag — confirm auto-failover re-armed). Apps reconnect (check
#    /drift + external probe for 0 sustained 5xx). CREATE EXTENSION postgis on a
#    scratch DB succeeds AND a replica stays streaming through the WAL replay (the
#    .so-present check — a missing .so crashes the replica replaying it).
ssh server5 'patronictl -c /etc/patroni/patroni.yml list'
```

**Rollback** (before any 17 checkpoint has run, i.e. immediately): stop Patroni,
`zfs rollback rpool/postgres@pre-pg17` on the leader, restore
`patroni.yml.bak-pg16` + `raft.bak-pg16` on all nodes, start Patroni, reinit
replicas from the rolled-back 16 leader. After 17 has taken writes, roll forward
only (restore from backup). **Post-window cleanup** (after a soak): `zfs destroy
rpool/postgres@pre-pg17`, run `delete_old_cluster.sh` (safe — `--link` data lives
in the 17 dir), `apt purge postgresql-16*`, remove the `*.bak-pg16` files, and
apply the `patroni`/`falco` roles to converge live config to the templates
(the live `patroni.yml` is hand-edited-to-17 and Falco's whitelist still names
the 16 binary path until re-applied).

**Notes:** no cross-glibc collation hazard here (all three nodes are Ubuntu
26.04 / glibc 2.43; `pg_upgrade` preserves collations — cf. B-146). A full
`REINDEX` is optional/trivial at this size. Folds with B-206 (server3 inventory
fold-in) + B-157 (de-triplicate `postgresql_*` vars — the `postgresql_version`
still lives in both `group_vars/all.yml` and `inventories/.../servers.yml`).

### Connection Pool Tuning (2026-04-27)

**Capacity model** — total ≈ 6 apps × 2 servers, transaction pooling end-to-end.

| Layer | Value | Source |
|---|---|---|
| Patroni `max_connections` | 300 | `group_vars/servers.yml` → `patroni.yml.j2` |
| Patroni `shared_buffers` | 8 GB | same |
| Patroni `effective_cache_size` | 32 GB | same |
| Patroni `work_mem` | 32 MB | same |
| PgBouncer `default_pool_size` | 30 (per db,user) | `pgbouncer.ini.j2` |
| PgBouncer `min_pool_size` | 5 (warm conns) | same |
| PgBouncer `reserve_pool_size` | 10 | same |
| PgBouncer `max_client_conn` | 1000 | same |

**Per-app Ecto `pool_size` defaults** (in each app's `config/runtime.exs`, env-overridable via `POOL_SIZE`):

| App | Pool | Why |
|---|---|---|
| ops_center | 15 | Oban 11 + LiveView |
| example_app | 50 | Oban 43 (7 queues) |
| blog_app | 25 | Oban 18 |
| third_app | 25 | Oban 20 |
| other_app | 20 | No Oban |

All apps also default `queue_target=200ms`, `queue_interval=2000ms` (env: `DB_QUEUE_TARGET`, `DB_QUEUE_INTERVAL`) so cold-start spikes don't drop requests.

**Per-project pool isolation (B-198, 2026-06-14)**: PgBouncer pools key on **(database, user)**,
so two apps on the *same* database but *different* users get *separate* server-connection pools.
`example_app_ingest` (the dedicated ingest VM) connects to the shared `example_app` DB as its own
login role `example_app_ingest` (member of `example_app`; declared in `group_vars/postgres.yml`
`postgresql_users` + `postgresql_role_memberships`, granted by `create-databases.yml`) precisely
so its heavy ingestion load can't exhaust the web VMs' `(example_app, example_app)` pool. The user is
**slug-derived** — `EnvBuilder` builds `DATABASE_URL` as `ecto://<project.slug>:…@pgbouncer/<db>`,
so a new DB-isolated project just needs the matching PG login role to exist (the pgbouncer
`userlist.txt` auto-regenerates from `pg_authid`, B-157). **Verify isolation:** on the primary,
`SELECT usename, count(*) FROM pg_stat_activity WHERE datname='example_app' GROUP BY usename` should
show `example_app` and `example_app_ingest` as distinct rows; `SHOW POOLS` lists a pool per (db,user).

**`server login failed: wrong password type` — a role that cannot reach Postgres at all (B-1148, 2026-08-17)**

Symptom: one PG role's connections die at PgBouncer while every other role is fine.
The client sees `FATAL: server login failed: wrong password type`; the PgBouncer log
shows the real reason on the *server* side:

```
cannot do SCRAM authentication: password is SCRAM secret but client
authentication did not provide SCRAM keys
```

**What it means.** `userlist.txt` holds SCRAM **verifiers** (generated from
`pg_authid`, B-157). A verifier authenticates a *client to PgBouncer*, but
PgBouncer cannot use it to log in *to Postgres* — for that it must replay SCRAM
keys captured from the client's own login ("pass-through"). When those keys are
not available for a role, every server login fails and the role is 100 % down.

**This is invisible to the usual check.** The verifier matches `pg_authid`
exactly, so a drift comparison says "healthy". Diagnose by *comparing paths*, not
by comparing the verifier:

```bash
# On a compute host. Direct works, pooled fails => this bug (not a bad password).
PGPASSWORD=… psql -h 10.80.5.1 -p 5432 -U <role> -d <db> -tAc 'select 1'   # direct
PGPASSWORD=… psql -h 127.0.0.1  -p 6432 -U <role> -d <db> -tAc 'select 1'   # pooled
grep 'did not provide SCRAM keys' /var/log/pgbouncer/pgbouncer.log \
  | sed -E 's/.*S-0x[0-9a-f]+: ([^@]+)@.*/\1/' | sort | uniq -c   # who is affected
```

**Fix (never hand-edit `userlist.txt` — the 30 s leader-update timer reverts it):**
add the role to `pgbouncer_plaintext_auth_users` in `infrastructure/group_vars/all.yml`
(it must go in *that* file — the leader-tracking playbook does not load
`inventories/production/group_vars/postgres.yml`), then:

```bash
ansible-playbook playbooks/deploy-core.yml --tags pgbouncer --limit compute
```

That writes the role's plain-text password to `/etc/pgbouncer/userlist-plaintext.tsv`
(0640 postgres:postgres) so PgBouncer needs no pass-through. `pgbouncer-userlist-sync`
— the single writer of `userlist.txt`, shared by the role and the timer — verifies
each plain-text password against that role's live `pg_authid` verifier and **refuses
to write** on a mismatch, so B-157's anti-drift guarantee is preserved. Currently
listed: `chat-service`, `coding_agent`.

**Per-DB extensions (pgvector, B-243)**: `pgvector` is installed cluster-wide as an
OS package by `roles/postgresql` (so a failover target can always service vector queries),
but `CREATE EXTENSION vector` is per-DB and needs the postgres superuser (the extension is
not "trusted", so a per-project DB owner cannot create it). The extensions are declared in
`group_vars/postgres.yml` `postgresql_extensions` and created on the leader by
`create-databases.yml` (`ops_center` and `third_app` carry `vector`). If an
ops_center migration fails with `could not open extension control file ".../vector.control"`
the OS package is missing on the leader (re-run the postgresql role); if it fails with a
permission error on `CREATE EXTENSION`, run `ansible-playbook playbooks/create-databases.yml`
to create it as the superuser. **Verify:** `sudo -u postgres psql ops_center -tAc "SELECT
extname FROM pg_extension WHERE extname='vector'"` on the leader.

**Read-only agent query roles (B-525, `<slug>_ro`)**: the agent DB-query capability
(`run_project_query` MCP tool, `docs/project-db-query.md`) connects as a per-project
`<slug>_ro` login role — SELECT-only, `default_transaction_read_only`, member of nothing,
own PgBouncer pool (keyed on `(db, <slug>_ro)`). Declared in `group_vars/postgres.yml`
(`postgresql_users` + `postgresql_ro_roles`), granted by `create-databases.yml`. Operating it:

- **Enable a project:** add the two `postgres.yml` entries (see playbook 07 §3.5), run
  `create-databases.yml`, refresh the pgbouncer userlist (`site.yml --tags pgbouncer`), then set
  `Project.agent_query_enabled = true` via the Ash `:update` action. The flag is the real on/off;
  the role is inert without it. (Setting the flag from a laptop: push an `.exs` into the
  ops-center VM via `fusebox-ctl ssh <vm> 'echo <base64> | base64 -d > /tmp/x.exs'`, then run it
  with `ssh -i /var/lib/firecracker/instances/<vm>/ssh/id_ed25519 root@<vm-ip> 'bin/ops_center rpc
  "$(cat /tmp/x.exs)"'` — per the vm-management runbook, `fusebox-ctl ssh` swallows stdout over a
  non-interactive outer SSH, and the per-VM key under `instances/<vm>/ssh/` is what the VM accepts
  (the shared `exec_key` predates the B-1452 key rotation).)
- **Credential columns (B-3142):** a table that holds secrets inside otherwise-readable rows
  (the blog's `blogs` settings table) is handled by an optional `column_grants` entry —
  `create-databases.yml` REVOKEs table SELECT on it and grants an explicit column list instead.
  Allowlist semantics: a column added later is not readable until listed in `postgres.yml`.
  Verify with `information_schema.column_privileges` for the grantee.
- **Disable:** set `agent_query_enabled = false` (immediate — the broker refuses before connecting).
  Optionally `DROP ROLE <slug>_ro` and remove the `postgres.yml` entries to fully deprovision.
- **Verify read-only:** `psql -h 172.20.N.1 -p 6432 -U <slug>_ro -d <slug> -c "SELECT 1"` works;
  `... -c "CREATE TABLE t(x int)"` fails with `cannot execute … in a read-only transaction`.
- **Rotate credential:** the `_ro` role shares the project's password; rotating it is the normal
  project DB-password rotation (update the vault value + the ops_center `DB_PASSWORD` Secret in
  lockstep, re-run `create-databases.yml` + userlist refresh). No separate `_ro` secret.
- **Monitor:** persistent `<slug>_ro` auth/pool errors show up in `SHOW POOLS` and PgBouncer logs
  as a failing `(db, <slug>_ro)` pool — same signal as any login-role breakage (the "server login
  has been failing" class). A dedicated notify-tier alert on `_ro` pool errors is an owed follow-up
  (B-530) — until then, watch PgBouncer logs / `query_audits` error rows.
- **Audit:** every query is recorded in `query_audits` (admin-readable; pruned at 30 days by
  `PruneReconcilerDecisions`). `SELECT project_slug, outcome, row_count, duration_ms, actor_email,
  executed_at FROM query_audits ORDER BY executed_at DESC LIMIT 50;` on the leader.

**Reading `SHOW POOLS`**:
- `cl_active`/`cl_waiting` → app-side checkouts; `cl_waiting > 0` for sustained periods means raise the app's `POOL_SIZE`.
- `sv_active`/`sv_idle` → real PG conns; if `sv_active` hits `default_pool_size` and `cl_waiting > 0`, raise `default_pool_size` (and potentially Patroni `max_connections`).
- `maxwait` → ms the longest waiting client has been queued; spikes here mean undersized pool somewhere.

**Applying changes**:
- PgBouncer: `ansible-playbook -i inventories/production playbooks/configure-pgbouncer.yml` then `systemctl reload pgbouncer` (no downtime).
- Patroni `max_connections` / `shared_buffers`: requires restart. Use `patronictl edit-config` to push new values to the DCS, then `patronictl restart <cluster> <member>` — replica first, then switchover, then old leader.

### PgBouncer Leader Tracking

PgBouncer dynamically follows the Patroni leader via `/usr/local/bin/pgbouncer-leader-update`. This script is triggered by:
1. **Patroni callbacks** (`on_role_change`, `on_start`) — immediate failover response
2. **Systemd timer** (`pgbouncer-leader-update.timer`) — safety net every 30s

**Leader = majority verdict, not the local Patroni (B-2525).** The script asks
every voter (server3/4/5) via `/usr/local/bin/patroni-quorum-leader` and routes
to the leader a majority of them name. On 2026-11-05 it asked only the local
Patroni, and a raft-wedged server5 kept naming itself leader, so server5's
PgBouncer stayed on its read-only local PostgreSQL for 7.5 h. Two guards:

- **No majority** (exit 2; journal says `no majority leader verdict`) → the
  current routing is KEPT, never guessed. Seeing this on one host means that
  host can't reach the other voters (WireGuard?); on every host, it means the
  cluster has no quorum.
- **Majority says this host leads but local PG is in recovery** → it waits ~10 s
  for promotion, then refuses to route to `127.0.0.1` (`refusing to route`).
  The timer retries every 30 s.

The same helper drives `pg-replica-proxy`'s health check
(`/usr/local/bin/pg-replica-check`): a member serves reads only if the majority
lists it and it is the leader or a streaming replica within the lag bound.
With `pg_replica_proxy_prefer_replica` set to `in_site` or `any_site` (B-5210),
a second backend, `pg_replica_followers`, checked by
`/usr/local/bin/pg-replica-check-follower`, admits replicas only. Reads go
there while one is UP and fall back to `pg_replica` (which admits the leader)
otherwise.

```bash
# Check which host PgBouncer is routing to
cat /etc/pgbouncer/databases.ini

# Check leader-update timer status
systemctl status pgbouncer-leader-update.timer

# View recent leader-update runs
journalctl -u pgbouncer-leader-update --since "1 hour ago" --no-pager

# Manually trigger a leader check
/usr/local/bin/pgbouncer-leader-update

# What each voter says, and the majority verdict (stderr explains it)
/usr/local/bin/patroni-quorum-leader http://10.80.3.1:8008 http://10.80.4.1:8008 http://10.80.5.1:8008

# Would the read-replica proxy admit a member? (0 = yes)
/usr/local/bin/pg-replica-check x x 10.80.5.1 5432; echo $?
# ... as a follower (replicas only, B-5210)? The leader answers 1.
/usr/local/bin/pg-replica-check-follower x x 10.80.5.1 5432; echo $?
curl -s "127.0.0.1:8405/;csv" | awk -F, '$1 ~ /^pg_replica/{print $1, $2, $18, $5}'

# If PgBouncer is routing to wrong host after failover
/usr/local/bin/pgbouncer-leader-update && systemctl reload pgbouncer
```

### Audit-table retention (B-107)

`reconciler_decisions` grows by ~19k rows/day (ShadowRun liveness series). It is
pruned to **14 days** daily at 04:20 UTC by `OpsCenter.Jobs.PruneReconcilerDecisions`
(batched deletes; also prunes `resolved` alerts older than **90 days**). Retention is
a manifest contract — §4 invariant 6.

```bash
# Health check: row counts + sizes of the audit tables (run on the leader)
sudo -u postgres psql -d ops_center -c "
  SELECT t.relname, t.n_live_tup, pg_size_pretty(pg_total_relation_size(c.oid))
  FROM pg_stat_user_tables t JOIN pg_class c ON t.relid = c.oid
  WHERE t.relname IN ('reconciler_decisions','alerts','vm_boot_tokens');"
# Expected steady state: reconciler_decisions ≈ 270k rows (14d × ~19k/day).
# If it is far above that, check the Oban job:
sudo -u postgres psql -d ops_center -c "
  SELECT state, max(completed_at) FROM oban_jobs
  WHERE worker = 'OpsCenter.Jobs.PruneReconcilerDecisions' GROUP BY 1;"
```

**Who is pinning xmin? (vacuum reports "dead row versions cannot be removed yet")**

```bash
# Oldest snapshot holders — zombie 'idle in transaction' backends from
# swap-reaped VMs were the 2026-06-07 culprits (B-108):
sudo -u postgres psql -c "
  SELECT pid, state, ROUND(EXTRACT(EPOCH FROM (now()-xact_start))) AS xact_age_s,
         LEFT(query,60)
  FROM pg_stat_activity WHERE backend_xmin IS NOT NULL
  ORDER BY xact_start NULLS LAST LIMIT 5;"
# Postgres now reaps these automatically: idle_in_transaction_session_timeout=5min
# (B-108, set in the Patroni DCS — verify with SHOW idle_in_transaction_session_timeout).
# Anything younger than 5min is a live transaction; leave it alone.
```

**One-off bloat repack (owed after first prune cycles):** deleting rows does not
shrink already-bloated files (`alerts` was 133 MB for 244 live rows on 2026-06-07).
In a maintenance window, on the **leader**:

```bash
# VACUUM FULL takes an exclusive lock — alerts is tiny (live rows), seconds:
sudo -u postgres psql -d ops_center -c "VACUUM FULL VERBOSE alerts;"
# reconciler_decisions after the first prune (~270k live in a 526MB file):
sudo -u postgres psql -d ops_center -c "VACUUM FULL VERBOSE reconciler_decisions;"
# The exclusive lock blocks reconciler decision WRITES for its duration (~seconds
# to low minutes). The control loop tolerates this (safe_read + retry next tick),
# but prefer a quiet window; do NOT run during an active deploy.
```

## WireGuard

```bash
# Check WireGuard status
wg show

# Check peer connectivity
ping -c 3 10.80.1.1  # from server2
ping -c 3 10.80.2.1  # from server1

# Check AllowedIPs include VXLAN range
wg show wg0 allowed-ips
# Should include 10.10.0.0/16
```

## Firewall

Core hosts run nftables from `roles/nftables` (`/etc/nftables.conf`); server3
uses `nftables-sentinel.conf.j2`; project nodes run UFW plus their own tables.
The old `iptables` commands that used to be listed here show nothing useful.

```bash
# Whole ruleset, with handles (rule order matters: nft stops at the first verdict)
nft -a list ruleset

# One chain
nft list chain inet filter input
nft list chain inet filter forward

# NAT (VM egress masquerade on the WAN iface and on wg0)
nft list table ip nat

# Validate a candidate file without loading it (exactly what Fusebox's
# pre-reboot check runs)
nft -c -f /etc/nftables.conf
```

### VXLAN injection guard (B-2712)

Guests never emit UDP/4789. VXLAN is encapsulated by the host kernel on
host-owned vxlan devices, so any guest-sourced 4789 is an injection attempt.
The drop sits at the **top** of both `input` and `forward`, before every
fc-bridge accept. Before 2026-11 the forward copy sat *after*
`iifname "fc-bridge" oifname "wg0" accept`, so it never fired.

```bash
# Both counters should stay at 0; a rising counter is a guest trying it.
nft -a list chain inet filter input   | grep 'udp dport 4789'
nft -a list chain inet filter forward | grep 'udp dport 4789'
```

If either line is missing, or sits below an fc-bridge accept, the host runs a
pre-B-2712 ruleset: re-run `site.yml --tags nftables -l <host>`. Tenant
isolation proper (guest↔guest, guest→host services) is B-1459, not this rule.

### Guest → Fusebox distribution guard (B-2714)

Fusebox is root-equivalent (B-1461), so its Erlang distribution port (EPMD
4369 + 9200–9210) is host root. Only the ops_center and build_agent VMs may
reach it from a guest. Identity is the **host-owned tap name**, not the guest's
IP: `table bridge fusebox_rpc` marks frames entering from `t-ops-*` /
`t-buil-*` taps (`nftables_fusebox_rpc_tap_prefixes`, mark
`nftables_fusebox_rpc_mark`). `input` (local Fusebox) and `forward` (a peer's
Fusebox over wg0) accept marked guests only.

```bash
# Counters: rpc-guest-* should grow with ops_center/build_agent reconnects;
# other-guest-* should stay flat.
nft list ruleset | grep b2714-
nft list table bridge fusebox_rpc
```

`nftables_fusebox_dist_enforce` selects the mode:
- `false` (observe): other guests are still **accepted**, only counted.
- `true` (enforce): other guests are dropped.

Flip to enforce only after the `other-guest-*` counters stay flat across an
ops_center swap and a build_agent bake. Each counter counts **new**
connections; established ones are accepted earlier.

**If ops_center loses Fusebox RPC after enforce** (reconciler `:nodedown`,
heartbeats stall):
1. Check the VM's tap name: `bridge link | grep fc-bridge`. It must start with
   a listed prefix.
2. If a rename broke it, add the prefix and re-run
   `site.yml --tags nftables -l <host>`.
3. Emergency: set `nftables_fusebox_dist_enforce: false` and re-run.

### Same-host guest ↔ guest L2 policy (B-2715)

`br_netfilter` is off, so a frame one VM sends straight to another VM's MAC on
`fc-bridge` never reaches the inet tables. `table bridge guest_l2` filters
exactly those frames (bridge `forward` hook, `fc-bridge` only; the per-project
`br-<slug>` VXLAN bridges are untouched). Allowed:

- same project ↔ same project, by host-owned tap prefix
  (`nftables_guest_l2_tap_prefixes`, e.g. example_app web ↔ ingest)
- ops_center's HealthChecker → each VM's app port (`nftables_guest_l2_app_ports`)
  plus the replies and ARP

Everything else between VMs is dropped (`nftables_guest_l2_enforce: true`) or,
in observe mode, accepted and recorded. A guest claiming the gateway IP in an
ARP sent to another guest is always dropped.

```bash
nft list chain bridge guest_l2 forward | grep b2715   # counters
nft list set bridge guest_l2 denied_pairs             # tap pairs (would be) dropped
```

`b2715-guest-l2-flood` is broadcast/multicast flooded between VMs (ARP who-has
for the gateway). The host answers that via input, so dropping the flood copy is
harmless.

**A new project** must be added to `nftables_guest_l2_tap_prefixes` before it
runs two VMs on one host, or its same-host replicas can't reach each other.
Its tap prefix is `t-` + the first 4 characters of its VM name + `-`.

**If something breaks after enforce**, check `denied_pairs` for the tap pair.
Emergency: re-run `site.yml --tags nftables -l <host> -e
nftables_guest_l2_enforce=false`.

### Kernel hardening sysctls (B-2719)

`roles/host_hardening` owns `/etc/sysctl.d/60-ops-center-hardening.conf`
(kptr/dmesg restrict, Yama ptrace, BPF, kexec, sysrq, `fs.protected_*`,
default-interface redirects). Networking-plane keys stay in
`99-ops-center-network.conf` (`host-network-params`). No key may be set by both
roles.

```bash
cat /etc/sysctl.d/60-ops-center-hardening.conf
sysctl kernel.kptr_restrict net.core.bpf_jit_harden kernel.kexec_load_disabled
```

The play reads every key back and fails if the live value differs. Two
reasons it can: the kernel lacks the key, or a later sysctl.d file overrides
it.

`kernel.kexec_load_disabled=1` and `kernel.unprivileged_bpf_disabled=1` are
**one-way until reboot**. To roll either back, remove the line from the role
defaults, re-run the play and reboot. If Falco starts dropping events after
rollout, look at `net.core.bpf_jit_harden` (2 → 1) first.

```bash
# Apply / re-apply (core and project nodes)
ansible-playbook -i inventories/production/hosts.yml playbooks/site.yml --tags host_hardening -l <host>
```

### CVE-2026-98432 mitigation (2026-11-01 to 2026-11-25, retired)

The interim mitigation (an nftables `table ip cve_2026_98432` dropping IPv4 TCP
with IP options, plus MPTCP off) was removed on 2026-11-25 (B-2421) once every
host ran a fixed kernel (Ubuntu 26.04 `7.0.0-43.43`+, changelog: "ipv4: free
inet_opt and ireq_opt after an RCU grace period") and every VM ran guest kernel
`6.18.56`+.

MPTCP stays off everywhere as standing attack-surface reduction
(`host-network-params` on core hosts, `90-mptcp-off.conf` on project nodes).

```bash
nft list tables | grep cve_2026_98432   # expect nothing
sysctl net.mptcp.enabled                # expect 0
uname -r                                # host: 7.0.0-43 or newer
# inside a VM: uname -r                 # expect 6.18.56+ (or newer)
```

If the table ever reappears, a host is running a stale `/etc/nftables.conf`:
re-run `site.yml --tags nftables` (core) or `sentinel.yml --tags nftables`
(server3).

## Networking

```bash
# Check all bridges
brctl show

# Check fc-bridge
ip addr show fc-bridge

# Check DNAT for WireGuard routing
iptables -t nat -L PREROUTING -n | grep DNAT

# Check IP forwarding
sysctl net.ipv4.ip_forward

# Check bridge-nf-call-iptables
sysctl net.bridge.bridge-nf-call-iptables
```

## VictoriaLogs

Two units per fc-bridge host (B-3079, 2026-11-25). Before the split one
instance served both ingest and select on `{fc_bridge_ip}:9428`, so every tenant
VM could read every project's and every host's logs.

| Unit | Listen | Role |
|------|--------|------|
| `victorialogs-insert.service` | `{fc_bridge_ip}:9428` | Insert-only frontend (`-select.disable`). Every guest, fusebox and app ships here, unauthenticated; it forwards to the store. |
| `victorialogs.service` | `{fc_bridge_ip}:9429` | The store (data in `/var/lib/victoria-logs`). HTTP basic auth on everything but `/health`. The only select API. |
| `victorialogs.service` | `{wg_ip}:5140` | Syslog TCP ingest (rsyslog, and db_voters' remote forward). |

The basic-auth user is `ops_center`; the password is vault
`vault_victorialogs_select_password`, installed at
`/etc/victoria-logs/store.password` (root:victorialogs 0640). ops_center holds
the same value as secret `ops_center/victorialogs_select_password`, bound to
`VICTORIALOGS_SELECT_PASSWORD`, and is the only reader. Agents (the coding_agent
SRE/ops agents included) read logs only through ops_center's `get_logs` /
`list_log_sources` MCP tools.

The role hands the password to ops_center itself (B-5113): its last task posts
the vault value to `/api/internal/victorialogs/select-password` with the shared
internal token. ops_center checks it against the store, stores it encrypted,
binds it, and restarts once when it changed. To rotate, change the vault value
and run `ansible-playbook playbooks/site.yml --tags victorialogs`: the store and
ops_center change in the same run, with a short window of 401s while the
control plane restarts. A missing or wrong password raises `LogsUnreadable`
(runbook `logs-unreadable.md`).

**Log flow:**
1. Host syslog → rsyslog → store TCP `{wg_ip}:5140` (conf: `50-victorialogs.conf`).
   db_voters (server3) forward to server4's `:5140` (`60-remote-victorialogs.conf`).
2. Guest UDP syslog → rsyslog on `{fc_bridge_ip}:514` (`40-vm-udp.conf`) → step 1.
3. Apps, fusebox, ops_center's `LogShipper` → HTTP `/insert/jsonline` on
   `{fc_bridge_ip}:9428` (`VICTORIALOGS_URL`) → the frontend → the store.

**Querying** (on the host). Keep the password out of argv (`ps` shows it):
hand it to curl as config on stdin.

```bash
B=http://172.20.N.1:9429   # this host's fc-bridge IP
vl() { printf 'user = "ops_center:%s"\n' "$(sudo cat /etc/victoria-logs/store.password)" | curl -s -K - "$@"; }

# Count lines per source without retrieving content (safe for secrets)
vl $B/select/logsql/query \
  --data-urlencode 'query=_time:1h | stats by (service, app_name) count()'

# Recent lines for one app
vl $B/select/logsql/query \
  --data-urlencode 'query=service:ops_center' --data-urlencode 'limit=10' --data-urlencode 'start=5m'

# Health (no auth) — both units
curl -s $B/health; curl -s http://172.20.N.1:9428/health

# Select on the frontend must be refused (400), and without the password (401)
curl -s -o /dev/null -w '%{http_code}\n' 'http://172.20.N.1:9428/select/logsql/query?query=*'
curl -s -o /dev/null -w '%{http_code}\n' "$B/select/logsql/query?query=*"

du -sh /var/lib/victoria-logs/
ss -tnp | grep 5140   # rsyslog forward: should show ESTAB
```

The guest path canary (`guest-path-canary.timer`) asserts every 5 min, from
inside a real guest, that neither port answers a select.

## Systemd Services

```bash
# Check status of key services
systemctl status patroni
systemctl status pgbouncer
systemctl status haproxy
systemctl status victorialogs victorialogs-insert
systemctl status wg-quick@wg0
systemctl status systemd-networkd        # owns fc-bridge (B-077: firecracker-network.service retired)
systemctl status cluster-networks
systemctl status build-vm              # server1 only
systemctl status ops_center-vm
systemctl status blog_app-vm
systemctl status third_app-vm
systemctl status pgbouncer-leader-update.timer
systemctl status db-backup.timer
systemctl status db-backup.service  # last run result

# Restart a service
systemctl restart <service>

# View logs
journalctl -u <service> --since "1 hour ago" --no-pager | tail -50
```

### Control-plane resource isolation (B-100)

The host daemons that keep the fleet alive run in a protected systemd slice
`control-plane.slice` (CPUWeight/IOWeight 10000); Firecracker tenant VMs run in
`firecracker.slice` (weight 50). Under CPU/IO contention the kernel hands the
control plane its weight share, so a tenant storm — the 2026-06-06 B-094 indexing
burst that drove a host to load ~24/8 cores — cannot starve fusebox, Patroni's
Raft heartbeat (B-098), PgBouncer, or HAProxy. Declared by the
`control_plane_isolation` Ansible role; reboot-safe.

```bash
# Verify the slices exist and carry the intended weights
systemctl show control-plane.slice -p CPUWeight -p IOWeight
systemctl show firecracker.slice   -p CPUWeight -p IOWeight

# Confirm each daemon actually landed in the protected slice
for u in fusebox patroni pgbouncer haproxy; do
  printf '%s -> ' "$u"; systemctl show "$u".service -p Slice --value
done   # each must print control-plane.slice

# Confirm tenant VMs land in the capped slice (set by fusebox's systemd-run --slice)
systemctl show 'fusebox-vm-*.service' -p Slice --value | sort -u   # firecracker.slice

# Live tree with resource accounting
systemd-cgtop --order=cpu
```

A `Slice=` change only applies when a unit (re)starts (it is not runtime-settable
via `set-property`). A fresh provision lands services in the slice immediately; an
existing fleet picks it up on the next restart or reboot. To apply live without a
reboot: `systemctl daemon-reload && systemctl restart <unit>` per service —
**Patroni replica first, then switchover, then old leader** (never bounce the
leader blind). The per-node Meili indexing concurrency is capped via the
`MEILI_INDEXING_QUEUE_LIMIT` env (default 20) — lower it to throttle a reindex
burst (coordinate with B-094).

## Boot Order

After a server reboot, services start in this order:

1. `wg-quick@wg0` — WireGuard mesh VPN
2. `patroni` / `postgresql` — Database (Raft DCS, no external dependencies)
3. `pgbouncer` — Connection pooling (runs `pgbouncer-leader-update --wait` as ExecStartPre to ensure Patroni is ready)
4. `haproxy` — Reverse proxy (reads `/etc/haproxy/services.d/`)
5. `fusebox` — BEAM-native host daemon (manages VMs, writes HAProxy configs)
6. `systemd-networkd` — owns `fc-bridge` (`172.20.N.0/24`) via `20-fc-bridge.network`. (B-077: the old `firecracker-network.service` was retired — it duplicated this and re-stomped `rp_filter` to 1; `ip_forward`/`rp_filter=0` now come from `/etc/sysctl.d/99-ops-center-network.conf`.)
7. `cluster-networks` — VXLAN overlays for Erlang clustering
8. `build-vm` — Build VM (server1 only, persistent rootfs)
9. `ops_center-vm`, `blog_app-vm`, `third_app-vm` — Project VMs

### App Auto-Restart (heart)

Apps inside VMs auto-start via `/sbin/init` and are supervised by **Erlang heart**. If the BEAM crashes (e.g. transient DB failure), heart re-executes `HEART_COMMAND` to restart it. The init script waits up to 120s for the health endpoint to return 200 before continuing.

**Standing rule (manifest §5.1 #18, post-2026-05-03):** Heart MUST be enabled at build time. Every BEAM-based project deployed via this infrastructure MUST include the line `-heart` in its `rel/vm.args.eex`. The init-script runtime injection (which also adds `-heart` to vm.args before launching) is a fallback only — deploy paths that bypass `/sbin/init` (e.g. `Fusebox.DeployOrchestrator.start_app` SSHing in and running `<release> daemon` directly) bypass the injection. The 2026-05-03 evening OpsCenter outage was exactly this gap: BEAM died from a PgBouncer connect timeout cascade, heart was supposed to restart it, but `-heart` was missing from vm.args (build-time omission) so the BEAM stayed dead until manual `fusebox-ctl ssh + ops_center daemon`.

Verification — all three checked into source control:
- `ops_center/rel/vm.args.eex` — present
- `build_agent/rel/vm.args.eex` — present
- `fusebox/rel/vm.args.eex` — present

Enforcement: `mix ops_center.lint_vm_args` (wired into the quality gate) fails the build if `-heart` is missing from `rel/vm.args.eex`.

`HEART_COMMAND` and `HEART_BEAT_TIMEOUT=30` are written into the env file by `OpsCenter.ControlPlane.EnvBuilder` for every project — no per-project setup needed beyond the vm.args line.

To deploy these boot services:
```bash
ansible-playbook playbooks/setup-boot-services.yml
```

To verify boot readiness:
```bash
# Check all VM services are enabled
systemctl is-enabled cluster-networks ops_center-vm blog_app-vm third_app-vm

# Check all services are active
systemctl is-active pgbouncer haproxy fusebox systemd-networkd cluster-networks \
  ops_center-vm blog_app-vm third_app-vm
```

## Fusebox (VM Management Daemon)

Fusebox is a BEAM-native replacement for the legacy fc-hostd Python daemon. It runs as the `fusebox` system user (non-root) with sudoers-whitelisted operations for privileged tasks (systemd-run, mount, ip tuntap, chown). OpsCenter connects via distributed BEAM RPC.

Firecracker VMs are managed as **systemd transient services** (`fusebox-vm-{name}.service`). VMs survive Fusebox restarts — on startup, Fusebox adopts running systemd services and reconnects via API sockets.

```bash
# Check status
systemctl status fusebox

# Restart (VMs stay running via systemd transient services)
systemctl restart fusebox

# Check logs
journalctl -u fusebox --since '10 minutes ago' --no-pager

# Full diagnostics (checks ERTS, OTP, env, service, RPC, cluster)
fusebox-ctl doctor

# Check cluster connectivity
fusebox-ctl rpc 'IO.inspect(Node.list())'

# List VMs
fusebox-ctl list

# List running VM systemd services
sudo systemctl list-units --type=service --state=active 'fusebox-vm-*'

# Check a specific VM's systemd service
sudo systemctl status fusebox-vm-<name>.service

# Get Firecracker PID for a VM
sudo systemctl show -p MainPID --value fusebox-vm-<name>.service

# Force-kill a stuck VM
sudo systemctl kill -s SIGKILL fusebox-vm-<name>.service

# Clean up failed transient services
sudo systemctl reset-failed 'fusebox-vm-*'
```

### User and Permissions

Fusebox runs as `fusebox:fusebox` (system user). Sudoers policy at `/etc/sudoers.d/fusebox` grants:
- **TAP devices**: `ip tuntap add/del`, `ip link set/del`
- **Systemd transient services**: `systemd-run --unit=fusebox-vm-*`, `systemctl stop/is-active/show/list-units fusebox-vm-*`
- **Image injection**: `mount -t ext4 -o loop`, `umount /tmp/fusebox-mount-*`
- **File ownership**: `chown` (for deploy pipeline)

Directories owned by `fusebox:fusebox`:
- `/opt/fusebox/` — install directory + SSH keys
- `/etc/fusebox/` — env config
- `/var/run/firecracker/` — VM instance dirs and sockets
- `/var/lib/firecracker/` — images and releases
- `/etc/firecracker/` — per-project env files

### Troubleshooting

```bash
# Check if fusebox user exists
id fusebox

# Verify sudoers (syntax check)
sudo visudo -cf /etc/sudoers.d/fusebox

# Test sudo permissions manually
sudo -u fusebox sudo -n systemctl list-units --type=service --state=active 'fusebox-vm-*'

# If "permission denied" on VM dirs, fix ownership
chown -R fusebox:fusebox /var/run/firecracker /var/lib/firecracker /etc/firecracker
```

Config: `/etc/fusebox/env` (BEAM distribution, cluster peers, resource limits). Deploy via `fusebox` Ansible role.

## Build Agent

Since 2026-04-28, the build agent lives in its own repo —
[your-org/build_agent](https://github.com/your-org/build_agent) — cloned into the build VM at `/build/build_agent`. It's a Mix release started as a daemon by `redeploy-build-agent.sh`.

```bash
# SSH into build VM
ssh -i /var/lib/firecracker/ssh/exec_key root@172.20.0.11
# (or, from the host: `fusebox-ctl ssh build-vm "<cmd>"`)

# Verify the running release
ps -ef | grep beam.smp | grep build_agent
curl -s http://127.0.0.1:4001/health | jq

# Update + restart in one shot (canonical path)
bash /build/redeploy-build-agent.sh
# Last line is "BUILD_AGENT_OK" on success.

# Manually pull only (no rebuild)
cd /build/build_agent && git fetch origin && git reset --hard origin/main
```

Environment: `/etc/app.env` inside the build VM (pushed from `/etc/firecracker/build_agent.env` on the host). Contains `OPS_CENTER_URL`, `INTERNAL_API_TOKEN`, `RELEASE_COOKIE`, `PORT`. Deploy via the `build_container` Ansible role.

The build VM authenticates to the new repo via `/root/.ssh/deploy_key_build_agent` (sourced from `vault_build_agent_deploy_key`) plus the `Host github-build_agent` SSH alias.

## Pre-baked VM Images

The `prebake-images` timer rebuilds per-project VM images daily at 3 AM. These images have project-specific packages pre-installed so deploys skip the package installation step.

```bash
# Check timer status
systemctl status prebake-images.timer
systemctl list-timers prebake-images.timer

# Run manually
systemctl start prebake-images.service

# Check logs
journalctl -u prebake-images.service --since today

# Verify pre-baked images exist
ls -lh /var/lib/firecracker/images/*-prebaked.ext4
```

Pre-baked images are stored at `/var/lib/firecracker/images/<slug>-prebaked.ext4`. The deploy pipeline uses these as the base for `image-inject` instead of `runtime-base.ext4`. If a prebaked image doesn't exist, the pipeline falls back to `runtime-base.ext4` and installs packages at deploy time.

The timer also copies prebaked images to server2 via SCP.
