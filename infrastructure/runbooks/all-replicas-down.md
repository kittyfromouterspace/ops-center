# All Replicas Down

**Symptom:** For project `<slug>`, every replica in `ProjectIntent.replica_servers` reports `health` in `[:down, :missing, :unknown]` (or has a stale heartbeat older than 2 minutes). DNS round-robins to both servers, so users see 502s on every request.

This is the only user-visible page in the system. If this fires, something is broken right now for real users.

## Likely Causes

1. **Both VMs crashed simultaneously.** Rare. Causes: bad release that crashes on boot, env file corruption pushed to both servers, OOM on both hosts.
2. **One VM crashed + the other was reaped by accident.** Common during the 2026-05-03 doom loop class — `swap_rollback` killed the keeper because `swap_target_version` was stale. Fixed by `9d739b3` + `b98855c` but worth checking.
3. **Network partition.** mgmt VXLAN down, OpsCenter can't receive heartbeats from either Fusebox; VMs may actually be fine.
4. **Stale ReplicaState rows.** `HeartbeatWatchdog` flipped `health: :down` because heartbeats stopped, but the VMs are running and the heartbeat path is broken (not the VMs).

## Diagnostic Commands

```bash
# 1. Confirm what the DB believes
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 6432 -U ops_center -d ops_center -x -c \
    \"SELECT s.name, rs.observed_version, rs.health, rs.last_heartbeat_at \
      FROM replica_states rs \
      JOIN projects p ON p.id=rs.project_id \
      JOIN servers s ON s.id=rs.server_id \
      WHERE p.slug='<slug>' ORDER BY s.name;\""

# 2. Are the VMs actually running on each server?
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 "fusebox-ctl list | grep <slug>"
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.12 "fusebox-ctl list | grep <slug>"

# 3. If a VM is listed but health is down, hit /health directly
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "curl -s -o /dev/null -w '%{http_code} %{time_total}s\n' --max-time 5 \
    http://<vm-bridge-ip>:<port>/health"

# 4. mgmt VXLAN check
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 "ping -c2 10.10.100.2"

# 5. External symptom — does the public domain serve?
curl -s -o /dev/null -w "%{http_code} %{time_total}s\n" --max-time 5 https://<public-domain>/
```

## Remediation

### Cause 1 — Both VMs crashed

Inspect the most recent app logs in VictoriaLogs:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "curl -s 'http://10.80.1.1:9428/select/logsql/query' \
    --data-urlencode 'query=app_name:<slug> AND level:error' \
    --data-urlencode 'limit=20' --data-urlencode 'start=10m'"
```

If a deploy just happened, roll back to the previous artifact via `/projects/<slug>/intent` (set `desired_version` to the prior known-good hash). The reconciler will swap.

### Cause 2 — Stale-target swap killed the keeper

Per `9d739b3` this should be impossible now, but verify by checking if `ReplicaState.swap_target_version` matches a hash that no longer exists on disk:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "ls /var/lib/firecracker/artifacts/<slug>/<swap_target_short>* 2>&1"
```

If the file doesn't exist, manually clear residuals (per the operator escape hatch §5.1 #15 once it ships, or DB UPDATE for now):

```sql
UPDATE replica_states
SET swap_phase='idle', swap_target_version=NULL, last_swap_error=NULL
WHERE project_id=(SELECT id FROM projects WHERE slug='<slug>');
```

Reconciler will dispatch a fresh swap on the next tick.

### Cause 3 — mgmt network (WireGuard) down

VMs are likely fine; OpsCenter just can't see them. Per-project VXLAN overlays were retired (B-047) — BEAM distribution + the heartbeat path now run over the WireGuard mesh direct. Restoring WireGuard connectivity restores heartbeats. See `docs/network-perfect-world.md` for the current topology + `infrastructure/runbooks/host-services.md` (WireGuard section).

### Cause 4 — Stale heartbeat (VMs are fine, heartbeat path broken)

Confirm the VMs are healthy via direct curl (diagnostic step 3). If yes, restart the in-VM heartbeat sender:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "fusebox-ctl ssh <slug>-<short-hash> 'systemctl restart <slug>'"
```

## Escalation

If no remediation works in 5 minutes and users are still 502'ing, fail over to a single working replica by setting `replica_servers` to `[<the_working_server>]` in the project intent. Halves capacity but stops the user-visible breakage.

If neither replica can be salvaged, this is a full project outage. Pause the intent (`UPDATE project_intents SET paused=true WHERE project_id=...`) so the reconciler stops trying to re-deploy a broken release while you investigate.
