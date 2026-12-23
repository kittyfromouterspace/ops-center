# Cron No Replica

**Rule:** `OpsCenter.Monitoring.Rules.CronNoReplica` (B-21)

**Symptom:** A project cron's newest run is `no_replica`: when the slot came, no replica had a heartbeat in the last 5 minutes, an observed IP and a passing HTTP check. The job did not run anywhere.

## Background

Crons run from the control plane, not inside a VM. That way one VM going down does not stop them: the request goes to any healthy replica, and fails over on connect errors or 502/503. Only when no replica is serving at all is the slot recorded as `no_replica`.

**Likely Causes**

- The whole project is down: every replica is stopped, failing its HTTP check, or not heartbeating. `AllReplicasDown` usually fires as well.
- A deploy or swap left no replica serving for a moment, right at the slot.
- The heartbeats are stale for a reason in the host agent, not the app.

**Diagnostic Commands**

```
# MCP
deployment_status(project: "<slug>")
active_alerts                                  # AllReplicasDown / AppHeartbeatStale for the project
list_health_checks                             # the HTTP checks the runner reuses
cron_runs(project: "<slug>", cron: "<name>")
```

**Remediation**

1. Restore the project first (follow `all-replicas-down.md`). The cron needs no fix of its own.
2. Once a replica serves, decide whether the skipped slot matters. If it does, `run_cron_now`. Catch-up does not apply here: the slot was acted on, it just found nobody to run it.
3. The alert resolves on the next run that reaches a replica.

**Escalation**

As for the project outage itself. If replicas are serving but runs still record `no_replica`, the runner and `HealthChecker` disagree about health. File a platform ticket with the `cron_runs` output and the replica list.
