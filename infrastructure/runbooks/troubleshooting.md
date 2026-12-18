# Troubleshooting Runbook

## App Not Starting in VM

**Symptom**: VM is running but HTTP returns 502 or connection refused.

```bash
# 1. Check VM serial console for boot errors
fusebox-ctl logs <vm> --lines 50

# 2. Check if BEAM is running
fusebox-ctl ssh <vm> "ps aux | grep beam | grep -v grep"

# 2. Check env file was pushed
fusebox-ctl ssh <vm> "cat /etc/app.env | head -5"

# 3. Try starting manually (use `daemon` not `start` — run_erl wraps the BEAM)
fusebox-ctl ssh <vm> "
  export HOME=/root; set -a; . /etc/app.env; set +a
  /opt/app/bin/<app> daemon
"

# 4. Check for crash logs
fusebox-ctl ssh <vm> "cat /opt/app/tmp/log/erlang.log.1 2>/dev/null | tail -30"
```

**Common causes**:
- Env file pushed after boot but init script already ran (start manually)
- Database not reachable (check PgBouncer: 172.20.1.1:6432 on server1, 172.20.2.1:6432 on server2)
- Missing env vars (compare /etc/app.env with template)
- Stale env file — container bindings were added but env file not regenerated. Fix: click "Regenerate Env" on the project page in OpsCenter, or redeploy (deploys now auto-regenerate env files)
- **`pkill -f beam.smp` kills heart too** — after pkill you MUST call `daemon` to restart; heart will NOT respawn

## LiveView Disconnects / "Something went wrong"

**Symptom**: Login page renders (HTML) but LiveView interactions crash.
Browser console shows WebSocket connection failed with 403 or connection refused.

**Cause**: Missing or wrong `PHX_HOST` env var. Phoenix uses it to set
`check_origin: ["https://#{host}"]`. If `host` is wrong (defaults to
`example.com`), the browser's `Origin: https://actual-domain.com` is rejected.

```bash
# 1. Check PHX_HOST in env file
grep PHX_HOST /etc/firecracker/<project>.env

# 2. Check current host inside the VM
/opt/app/bin/<app> eval 'IO.puts(Application.get_env(:<app>, <App>Web.Endpoint)[:url][:host])'

# 3. Test WebSocket with Origin header (browser simulation)
curl -s -o /dev/null -w "%{http_code}\n" \
  -H "Upgrade: websocket" -H "Connection: Upgrade" \
  -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: test" \
  -H "Origin: https://<domain>" \
  https://<domain>/live/websocket
# Expected: 101. 403 = check_origin mismatch; timeout = HAProxy tunnel issue
```

**Fix**: Add `PHX_HOST=<domain>` to the env file and push/restart:
```bash
echo "PHX_HOST=<domain>" >> /etc/firecracker/<project>.env
# then restart the app to pick it up
```

## HAProxy Backend IP Keeps Reverting

**Symptom**: HAProxy backend has stale IPs. You manually fix them in
`/etc/haproxy/haproxy.cfg`, but the HAProxyDeriver (running inside the
app VM) reverts them on its next cycle.

**Cause**: The ops_center app's HAProxyDeriver manages the backend inline
in `haproxy.cfg`. It discovers VM IPs from the database/fusebox state.
If the project's `vm_ip` in the DB or fusebox state is stale, the deriver
reverts to the old IP.

**Check**: Look at the actual running VM IP vs the deriver's config:
```bash
fusebox-ctl list | grep <project>         # actual running IP
grep -A 10 "^backend be_<project>" /etc/haproxy/haproxy.cfg  # deriver's config
```

**Note**: The `services.d/*.cfg` files are NOT included in `haproxy.cfg`.
Manually editing them has no effect. The deriver edits `haproxy.cfg` inline.

## VM Can't Reach Database

```bash
# From inside VM, test PgBouncer
# server1: 172.20.1.1:6432, server2: 172.20.2.1:6432
fusebox-ctl ssh <vm> "
  timeout 3 bash -c 'echo > /dev/tcp/<bridge_gateway>/6432' && echo OK || echo FAIL
"

# Check PgBouncer is listening on bridge IP
ss -tlnp | grep 6432

# Check iptables allows fc-bridge to host
iptables -L INPUT -n | grep 172.20.0
```

## Database SASL Authentication Failed

**Symptom**: App logs show `FATAL 08P01 (protocol_violation) SASL authentication failed`
continuously. Login page reloads without error (LiveView can't query DB for auth).

**Auth chain**: App (Postgrex/SCRAM) → PgBouncer (verifies via userlist.txt) → PostgreSQL (verifies via pg_hba.conf)

```bash
# 1. Check app logs for the specific error
fusebox-ctl ssh <vm> "tail -20 /opt/app/tmp/log/erlang.log.1"

# 2. Check PgBouncer log for details
tail -20 /var/log/pgbouncer/pgbouncer.log
# "password authentication failed" = client→PgBouncer mismatch
# "wrong password type" = PgBouncer→PostgreSQL auth method mismatch
# "SASL authentication failed" = SCRAM handshake failed

# 3. Verify DATABASE_URL password encoding
fusebox-ctl ssh <vm> "grep DATABASE_URL /etc/app.env"
# Password slashes must be single-encoded: %2F (NOT double-encoded %252F)
# If password has no special chars, no encoding is needed

# 4. Test PgBouncer auth from host
PGPASSWORD='<password>' psql -h 127.0.0.1 -p 6432 -U <user> -d <db> -c 'SELECT 1;'

# 5. Test direct PostgreSQL (bypass PgBouncer)
PGPASSWORD='<password>' psql -h 127.0.0.1 -p 5432 -U <user> -d <db> -c 'SELECT 1;'

# 6. Check pg_hba auth methods match PgBouncer expectations
sudo -u postgres psql -c "SELECT address, auth_method FROM pg_hba_file_rules WHERE address IS NOT NULL;"
# All should be scram-sha-256 (not md5)

# 7. Check PgBouncer userlist has SCRAM hashes from PostgreSQL
cat /etc/pgbouncer/userlist.txt
# Must contain SCRAM-SHA-256 hashes (from pg_authid.rolpassword), NOT plaintext.
# To refresh: query PG for the hash and update userlist:
#   HASH=$(sudo -u postgres psql -tA -c "SELECT rolpassword FROM pg_authid WHERE rolname='<user>'")
#   Update /etc/pgbouncer/userlist.txt with: "<user>" "$HASH"
#   systemctl reload pgbouncer

# 8. For cross-server routing (replica→leader), PgBouncer SCRAM pass-through
#    doesn't work for backend auth. Use direct PG connection instead:
#    DATABASE_URL=ecto://<user>:<pass>@<leader_wg_ip>:5432/<db>
```

**Common causes**:
- Double-encoded `%2F` in DATABASE_URL (`%252F` instead of `%2F`)
- PgBouncer userlist has wrong SCRAM hash (password was changed but userlist not refreshed)
- **Password changed on server1 but NOT on server2** — Each server runs its own PgBouncer
  (server1: `172.20.1.1:6432`, server2: `172.20.2.1:6432`). Both userlist.txt files
  must be updated independently.
- pg_hba rule ordering: `local all all scram-sha-256` before `local all postgres trust` (trust rule never matches)
- Cross-server PgBouncer: SCRAM backend auth fails — use direct PG connection or WireGuard routing
- Stale pg_hba rules not synced after Patroni config change (run `patronictl reload`)

## SSH to VM Fails

```bash
# Check VM is running
fusebox-ctl list | grep <vm>

# Check VM IP is reachable
ping -c1 172.20.0.<ip>

# Check SSH is running inside
fusebox-ctl ssh <vm> "ss -tlnp | grep 22"

# Check authorized_keys
fusebox-ctl ssh <vm> "cat /root/.ssh/authorized_keys"
```

## Cluster Nodes Not Connecting

```bash
# 1. Verify both nodes are running with distribution
fusebox-ctl ssh <vm1> "/opt/app/erts-*/bin/epmd -names"
fusebox-ctl ssh <vm2> "/opt/app/erts-*/bin/epmd -names"

# 2. Check TCP connectivity on cluster network
fusebox-ctl ssh <vm1> "
  timeout 3 bash -c 'echo > /dev/tcp/<vm2_cluster_ip>/4369' && echo OK || echo FAIL
  timeout 3 bash -c 'echo > /dev/tcp/<vm2_cluster_ip>/9100' && echo OK || echo FAIL
"

# 3. Check MAC uniqueness (same MAC = ARP failure)
bridge fdb show br br-<slug> | grep -v permanent

# 4. Check VXLAN peer FDB entry
bridge fdb show dev vx-<slug> | grep "00:00:00:00:00:00"
# Should show peer WireGuard IP

# 5. Check cookies match
diff <(ssh root@server1 'grep RELEASE_COOKIE /etc/firecracker/<app>.env') \
     <(ssh root@server2 'grep RELEASE_COOKIE /etc/firecracker/<app>.env')

# 6. Check WireGuard connectivity
ping -c1 10.80.2.1  # from server1
wg show wg0
```

## Build Trigger Fails

**Symptom**: Deploy fails immediately with build trigger errors.

**Cause**: OpsCenter communicates with the Build Agent via Fusebox RPC. If the Fusebox node is unreachable or the build VM is down, builds will fail.

```bash
# 1. Verify Fusebox is running and clustered
fusebox-ctl doctor

# 2. Verify Build Agent is running in build VM
fusebox-ctl ssh build-vm 'ps aux | grep build_agent'

# 3. Check Fusebox node connectivity from OpsCenter VM
fusebox-ctl ssh ops-center-$(hostname) 'export HOME=/root; set -a; . /etc/app.env; set +a; /opt/app/bin/ops_center remote_eval "IO.inspect(Node.list(), label: :connected_nodes)"'
```

**How routing works**: OpsCenter connects to Fusebox via BEAM distribution (RPC). Each server runs Fusebox at its management VXLAN IP (10.10.100.x). The Build Agent runs on server1's build VM and is reached via Fusebox SSH exec.

## Deploy Fails with `copy_release (pull from peer)` ehostunreach

**Symptom**: Build succeeds but deploy fails with `copy_release (pull from peer) failed: connection error: %Req.TransportError{reason: :ehostunreach}`.

**Cause**: The deploy pipeline copies the release tarball between servers via WireGuard. If WireGuard peers are misconfigured, servers can't reach each other.

```bash
# 1. Check WireGuard connectivity between servers
ping -c2 -W3 10.80.2.1  # from server1 to server2
wg show wg0  # check peer list and handshake timestamps

# 2. If a peer is missing, add it (no restart needed)
wg set wg0 peer <PUBLIC_KEY> \
  allowed-ips <WG_IP>/32,<BRIDGE_SUBNET> \
  endpoint <PUBLIC_IP>:<WG_PORT> \
  persistent-keepalive 25

# 3. Persist the change
wg-quick save wg0

# 4. Verify
ping -c2 <peer_wg_ip>

# 5. To make permanent via Ansible, re-run:
ansible-playbook infrastructure/playbooks/deploy-core.yml --tags wireguard
```

**Common cause**: Adding new servers to Ansible inventory but not re-running the WireGuard playbook on existing servers. The `wg0.conf` template iterates `groups['servers']` for core peers and `wireguard_extra_peers` for additional peers, but the config file on disk won't update until the playbook runs.

## Build VM Not Accessible

```bash
# Check build VM status (VM name is build-agent, not build-vm)
fusebox-ctl list | grep build-agent

# If stopped or failed, reset and start it.
# IMPORTANT: must include --sidecar (persistent toolchain disk) and correct IP.
# The IP is 172.20.1.11 on server1 (fc-bridge is 172.20.1.1/24).
# Memory minimum is 8192 — the old 4096 limit caused OOM kills during npm builds.
systemctl reset-failed fusebox-vm-build-agent.service 2>/dev/null || true
rm -rf /var/lib/firecracker/instances/build-agent/  # clear stale instance copy if present
fusebox-ctl start build-agent \
  --image /var/lib/firecracker/images/build-container.ext4 \
  --sidecar /var/lib/build_agent/cache.ext4 \
  --ip 172.20.1.11 --memory 8192 --cpu 6 --persistent

# After start, push the env file and re-run init-extra.sh to start the daemon.
# (The fresh rootfs copy won't have /etc/app.env baked in.)
fusebox-ctl push-env build-agent /etc/firecracker/build_agent.env
fusebox-ctl ssh build-agent "/etc/init-extra.sh"

# Verify build agent connected to Fusebox cluster
source /etc/fusebox/env && export HOME=/opt/fusebox
/opt/fusebox/bin/fusebox rpc "Node.list() |> IO.inspect()" 2>&1 | grep build_agent
# Should show: build_agent@172.20.1.11

# Test SSH (uses Fusebox exec key, not host key)
fusebox-ctl ssh build-agent hostname
```

**Failure mode: init-extra.sh exits non-zero immediately**

If `journalctl -u fusebox-vm-build-agent.service` shows `WARNING: /etc/init-extra.sh exited non-zero`
right after boot, the source image has a stale `init-extra.sh`. Patch it:

```bash
# The fix is already in the Ansible role — copy it into the mounted source image
cp infrastructure/roles/build_container/files/init-extra.sh \
   /mnt/fusebox_build/etc/init-extra.sh
# Then restart the VM as above
```

**Fusebox stops the VM after ~2 minutes**

Fusebox's health check kills the VM if the build_agent BEAM doesn't join the cluster.
Check init-extra.log inside the VM for the cause:
```bash
fusebox-ctl ssh build-agent "tail -30 /var/log/init-extra.log"
```

## GitHub Webhook Not Triggering Build

```bash
# Check OpsCenter logs for webhook
fusebox-ctl ssh <ops-center-vm> "
  export HOME=/root; set -a; . /etc/app.env; set +a
  /opt/app/bin/ops_center remote <<EOF
require Logger
Logger.info(\"webhook test\")
EOF
"

# Check webhook secret matches
grep GITHUB_WEBHOOK_SECRET /etc/firecracker/ops_center.env

# Test webhook manually
curl -X POST https://ops-center.example.com/api/webhooks/github \
  -H "Content-Type: application/json" \
  -H "X-Hub-Signature-256: sha256=..." \
  -d '{"ref": "refs/heads/main", ...}'
```

## App Crashes with `nodistribution`

**Symptom**: App crashes immediately with `{failed_to_start_child,net_kernel,{'EXIT',nodistribution}}`.

**Cause**: Missing or incomplete clustering env vars. ALL of these must be in the env file:

```
RELEASE_DISTRIBUTION=name
RELEASE_COOKIE=<cookie>
CLUSTER_IP=10.10.<net>.<idx>
RELEASE_NODE=<app>@10.10.<net>.<idx>
CLUSTER_NODES=<app>@10.10.<net>.1,<app>@10.10.<net>.2
```

**Fix**: Check the env file has all vars, then restart:
```bash
grep -E 'RELEASE_|CLUSTER' /etc/firecracker/<project>.env
# If missing, copy from server1 and adjust CLUSTER_IP/RELEASE_NODE
```

## Build VM Disk Full

**Symptom**: `npm install` or `mix deps.get` fails with `ENOSPC: no space left on device`.

The build VM has an 8GB persistent rootfs shared across all projects.

```bash
# Check space
fusebox-ctl ssh build-vm "df -h /"

# Clean _build directories (deps stay cached)
fusebox-ctl ssh build-vm "rm -rf /opt/build/*/_build"

# Clean npm cache
fusebox-ctl ssh build-vm "rm -rf /root/.npm/_cacache"

# Remove old tarballs
fusebox-ctl ssh build-vm "rm -f /opt/build/*.tar.gz"
```

## Disk Space Issues

```bash
# Check disk usage
df -h

# Find large files
du -sh /var/lib/firecracker/images/* | sort -h | tail -10
du -sh /var/lib/firecracker/instances/* | sort -h | tail -10

# Clean up old VM images
fusebox-ctl cleanup --keep 3

# Clean up old releases
ls -lh /var/lib/firecracker/releases/<project>/
```

## Emergency: App Completely Down

```bash
# 1. Check if VM is running
fusebox-ctl list

# 2. If not, find the latest working image
ls -lt /var/lib/firecracker/images/<project>_*.ext4 | head -5

# 3. Start with the latest image
fusebox-ctl start <project>-emergency \
  --image /var/lib/firecracker/images/<latest>.ext4 \
  --ip 172.20.0.<ip> --memory 1024 --cpu 2 \
  --cluster-bridge br-<slug> --cluster-ip 10.10.<net>.<idx>

# 4. Push env and start
fusebox-ctl push-env <project>-emergency /etc/firecracker/<project>.env
fusebox-ctl ssh <project>-emergency "
  export HOME=/root; set -a; . /etc/app.env; set +a
  /opt/app/bin/<app> start &
"

# 5. Verify
curl -s http://172.20.0.<ip>:4000/health
```
