# Cron Check-in Late

**Rule:** `OpsCenter.Monitoring.Rules.CronCheckinLate` (B-42)

**Symptom:** A check-in cron (kind `checkin`, a job the app schedules itself) did not report a successful run in time. Either the newest slot older than the cron's `grace_s` has no `succeeded` check-in, or the newest check-in reported `fail`.

## Background

For a check-in cron OpsCenter does not run anything. The app's own scheduler (an in-app scheduler, a queue's repeatable job) runs the job and reports `start`, `success` or `fail` to `POST /api/internal/crons/<name>/checkin` with its runtime grant (`HEARTBEAT_TOKEN`), usually through the runtime helpers (`checkin`/`with_checkin`, `cronCheckin`/`withCronCheckin`, `CronCheckin`). A ping belongs to the newest slot at or before the ping time plus one minute. Slots before the cron was declared never count; paused crons never alert.

Unlike kind `http`, this cannot run while every VM is down: OpsCenter can only report the miss.

**Likely Causes**

- **No row for the slot:** the app's scheduler did not run the job (scheduler process down, every replica down, a lock held by a dead worker), or the app could not reach OpsCenter (no `HEARTBEAT_TOKEN` grant, wrong endpoint, network).
- **`running` without a result:** the job hung or crashed before it could report, or it takes longer than `grace_s`.
- **`failed`:** the job reported a failure; the row carries the error class.
- The schedule declared in OpsCenter no longer matches the app's own schedule.

**Diagnostic Commands**

```
# MCP
list_crons(project: "<slug>")                   # schedule, grace, last check-in, PAUSED flag
cron_runs(project: "<slug>", cron: "<name>")    # status per slot, error class
get_logs(project: "<slug>", filter: "<job or scheduler name>")   # the app's own logs
deployment_status                               # are the project's replicas up?
```

**Remediation**

1. No rows at all: check the app's scheduler and that the runtime helper is wired to this cron name. Check the VM has `HEARTBEAT_TOKEN` (a runtime grant): a 403 `grant_required` in the app's logs means it only has the shared bearer.
2. A hung or slow job: fix the job, or raise `grace_s` above its real duration with `set_cron`.
3. A failure: read the app's logs for the error class and fix the job. The alert resolves with the next successful check-in.
4. Schedules out of step: correct the cron in OpsCenter with `set_cron`, or pause it while the job is retired.

**Escalation**

The job and its scheduler belong to the project owner. Escalate to the platform owner only when check-ins from several projects stop at once (the check-in endpoint or the grants are failing).
