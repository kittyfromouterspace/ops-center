# Cron Missed

**Rule:** `OpsCenter.Monitoring.Rules.CronMissed` (B-21)

**Symptom:** A due cron slot never started. Either the scheduler has not acted on a slot that is more than 5 minutes old (the cursor `last_slot_at` is behind), or the newest slot was recorded `skipped_missed` and nothing has run since.

## Background

The leader runs `OpsCenter.Jobs.CronTick` every minute (Oban Cron). For each cron it either runs the newest due slot, records it `skipped_missed`, or, with `catch_up: latest` inside `catch_up_window_s`, runs the newest missed slot once. Slots missed while the scheduler was down are never replayed in a burst.

**Likely Causes**

- Many crons at once: the scheduler is down. There is no Oban leader, the `default` queue is stuck, or `CronTick` crashes.
- One cron: its spec no longer validates (look for a warning in the tick log), or the tick errors on that cron.
- `skipped_missed`: ops_center was down or failing over at the slot, and the cron has `catch_up: none`.

**Diagnostic Commands**

```
# MCP
list_crons(project: "<slug>")                   # next run, last run, PAUSED flag
cron_runs(project: "<slug>", cron: "<name>")
get_logs(query: "CronTick")                     # tick warnings and errors
cluster_status                                  # which node leads
```

**Remediation**

1. Scheduler down: fix the leader or Oban (platform). The cursor catches up on the next tick. With `catch_up: latest`, the newest missed slot runs once.
2. One cron: correct its spec with `set_cron`.
3. A slot that mattered: `run_cron_now`.
4. If missed slots must run after an outage from now on, set `catch_up: "latest"` (and `catch_up_window_s`) with `set_cron`.

**Escalation**

A scheduler-wide miss is a platform incident: open one and page the platform owner. A single cron is the project owner's.
