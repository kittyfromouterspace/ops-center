# Cron Overrun

**Rule:** `OpsCenter.Monitoring.Rules.CronOverrun` (B-21)

**Symptom:** A cron outruns its slot. Either a run has been marked `running` for more than two minutes past its `timeout_s` (the runner died without recording a result), or the newest scheduled slot was `skipped_overlap` because the previous run was still in flight.

## Background

With `overlap: skip` (the default), a slot is skipped while an earlier one is still running, so two copies never run side by side. The runner gives up on the request at `timeout_s` and records `timeout`. A row that stays `running` means the runner did not finish: a node restart or a crash mid-request.

**Likely Causes**

- The job got slower than its interval: data growth, or a slow dependency.
- `timeout_s` is set longer than the interval, so slots overlap by design.
- A control-plane node restarted during a run (a stale `running` row). The next slot takes over once the row is past its timeout plus grace.

**Diagnostic Commands**

```
# MCP
cron_runs(project: "<slug>", cron: "<name>")    # duration_ms vs the interval and timeout_s
list_crons(project: "<slug>")
get_logs(project: "<slug>")                     # what the job did during the slot
```

**Remediation**

1. Make the interval longer than the job: space the schedule, or make the job cheaper.
2. If overlapping is safe for this job (idempotent and concurrent-safe), `set_cron` with `overlap: "allow"`.
3. A stale `running` row after a restart needs no action. It stops blocking once past `timeout_s` plus the grace, and the alert resolves on the next run.

**Escalation**

If runs stay `running` without a node restart, the runner is leaking. File a platform ticket with the `cron_runs` output.
