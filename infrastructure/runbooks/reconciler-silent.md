# Reconciler Silent

**Symptom:** No `ReconcilerDecision` rows have been inserted for >5 minutes. The control loop is dead — no convergence, no swap progress, no self-healing happening anywhere in the platform.

This is the highest-priority page in the system. Every other rule depends on the reconciler being alive.

## Self-healing

The `ReconcilerWatchdog` monitors `[:ops_center, :reconciler, :decided]` telemetry
events. When telemetry resumes after a silence period, the watchdog **automatically
resolves** the alert. If you receive a `reconciler_silent` page that resolves on its
own within a few minutes, the cause was likely a transient network blip or brief
cluster split (same root cause as the BEAM "not responding" disconnects over WireGuard).

## Likely Causes

1. **DB pool exhaustion** (most common — caused 2026-05-03 outage). Reconciler.Loop crash-restarts on `Ash.read` failure, supervisor re-fires `:reevaluate_all`, hammers the same starved pool, crashes again. Self-DDoS. Note: commit `e145330` made the loop crash-proof, so this should be rare now — but the underlying pool starvation can still happen if multiple OpsCenter VMs are running.
2. **Multiple OpsCenter VMs on the same IP** (also caused 2026-05-03). Phased-swap reaper failed to stop the old VM, both run on `172.20.0.12`, both query the DB, pool tips over.
3. **Patroni leader switchover in progress.** PgBouncer briefly can't reach the leader; reads fail. Self-heals in 30-60s.
4. **OpsCenter VM completely down.** No process to evaluate.

## Diagnostic Commands

```bash
# 1. Confirm the silence — see when the last decision was actually written
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 6432 -U ops_center -d ops_center -c \
    \"SELECT max(inserted_at), now() - max(inserted_at) AS gap FROM reconciler_decisions;\""

# 2. Are there multiple ops-center VMs running on server1?
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 "fusebox-ctl list | grep ops-center"

# 3. Is OpsCenter responding to /health?
curl -s -o /dev/null -w "%{http_code} %{time_total}s\n" --max-time 5 \
  https://ops-center.example.com/health

# 4. Pool exhaustion footprint — look for queue_timeout in the last 2 min
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "curl -s 'http://10.80.1.1:9428/select/logsql/query' \
    --data-urlencode 'query=service:ops_center AND _msg:*queue_timeout*' \
    --data-urlencode 'limit=3' --data-urlencode 'start=2m'"

# 5. Reconciler loop process state
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "fusebox-ctl ssh ops-center-<hash> 'pgrep -af beam | head -1'"
```

## Remediation

Try in order; stop when reconciler resumes producing decisions.

### Cause 1 — DB pool exhaustion

Per the manifest §5.1 #9 fix in `e145330`, the loop should not crash on a transient DB error. If it's still silent after pool errors, something else is wrong — go to cause 2.

### Cause 2 — Multiple ops-center VMs on the same IP

Reap the superseded VMs:

```bash
# Identify the keeper (the one matching ProjectIntent.desired_version)
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 6432 -U ops_center -d ops_center -At -c \
    \"SELECT desired_version FROM project_intents pi \
      JOIN projects p ON p.id=pi.project_id WHERE p.slug='ops_center';\""

# Stop every ops-center-* VM that doesn't match the desired hash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "fusebox-ctl stop ops-center-<superseded-short-hash>"

# Verify only the keeper remains
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 "fusebox-ctl list | grep ops-center"
```

### Cause 3 — Patroni leader switchover

Wait 60s. Re-check `patronictl list` (host-services runbook). Self-heals.

### Cause 4 — OpsCenter VM down

Cold-restart via fusebox (per `troubleshooting.md` "Emergency: App Completely Down").

## Escalation

If none of the above, the reconciler logic itself may be the bug — flip to `:shadow` mode to stop the bleeding while investigating:

```bash
# In OpsCenter env file
config :ops_center, :reconciler_mode, :shadow
# Restart OpsCenter
```

This stops the actuator from acting on decisions but keeps the diagnostic stream alive. From there, work the reconciler logs in VictoriaLogs to identify the failure mode.
