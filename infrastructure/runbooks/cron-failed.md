# Cron Failed

**Rule:** `OpsCenter.Monitoring.Rules.CronFailed` (B-21)

**Symptom:** A project cron's newest finished runs are all `failed` or `timeout`: one run for a cron that runs hourly or less often, three in a row for a more frequent one. The control plane reached a replica, and the app answered with an error or did not answer within `timeout_s`.

## Background

The control plane runs project crons: on each slot, the leader sends the cron's request (`method path`) to one fresh replica. `CronRun` rows hold the result for 30 days. A `timeout` is never retried on another replica, because the job may already be running there.

**Likely Causes**

- A bug or a failing dependency (database, object store, a mail provider) in the job's own code.
- `401`/`403`: the app's expected secret differs from the project's binding that `secret_env` names, often after a rotation on one side only.
- `404`/`405`: the path or method moved in a new app version.
- `timeout`: the job got slower than `timeout_s`, often because of data growth.

**Diagnostic Commands**

```
# MCP
list_crons(project: "<slug>")
cron_runs(project: "<slug>", cron: "<name>")          # status, HTTP status, error, replica
get_logs(project: "<slug>", query: "component:cron cron:<name>")   # body excerpt per run
get_logs(project: "<slug>")                            # the app's own log around the slot
get_env(project: "<slug>")                             # is the secret binding active?
```

**Remediation**

1. Fix the cause in the app (a deploy) or in the binding (`set_secret` / `set_binding`). Never paste the secret into a ticket.
2. Wrong path, method or header: `set_cron` with the corrected value.
3. Timeouts: raise `timeout_s` with `set_cron` (up to 3600) or make the job cheaper. If runs start to overlap, see `cron-overrun.md`.
4. Confirm with `run_cron_now`, then `cron_runs`. The alert resolves on the next success.
5. To stop the noise while you fix it: `pause_cron`. Remember `resume_cron`.

**Escalation**

If the job is business-critical (payments, reservations, reminders) and a fix is not quick, tell the project owner what is not happening. Run it by hand with `run_cron_now` once the cause is fixed.
