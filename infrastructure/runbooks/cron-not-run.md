# Cron Not Run

**Symptom:** A cron job or scheduled task in an application failed or did not execute when expected.

## Likely Causes

1. **Application error.** The cron job's code threw an unhandled exception (e.g., database connection pool exhaustion, missing data, API timeout).
2. **Scheduler misconfiguration.** The cron schedule was misconfigured or disabled during a deploy.
3. **VM restart.** The VM restarted mid-cron and the in-memory scheduler did not re-enqueue the job.
4. **Resource exhaustion.** Memory or CPU limits prevented the cron from completing within its timeout.

## Diagnostic Commands

```bash
# 1. View the finding's agent context (most actionable)
# Navigate to /log-analysis and select the finding for full diagnostic context.

# 2. Query VictoriaLogs for the specific cron's recent history
# Replace <slug> and <cron_name> with values from the finding
curl -s "http://localhost:9428/select/logsql/query?query=(service:<slug> OR app_name:<slug>) AND _msg:~'<cron_name>'&start=1h&limit=50" | jq -r '._msg'

# 3. Check the application's health and recent deploys
# Navigate to /drift?project=<slug>

# 4. Check if the VM running the service is healthy
# Navigate to /vms and filter by the project slug
```

## Remediation

### Cause 1 — Application error

Read the error message in the finding's evidence. The most common fix is in the cron job's implementation:

1. Navigate to `/log-analysis` and click the finding for full agent context
2. Read the "Suggested Fix" section for the specific error
3. If the error is transient (timeout, connection), the cron may self-recover on its next run
4. If the error is persistent, fix the underlying issue in the application code

### Cause 2 — Scheduler misconfiguration

Check the application's scheduler config:

1. Compare the current config with the last known-good deploy
2. Ensure the cron schedule expression is correct
3. Ensure the cron job module is not disabled or commented out

### Cause 3 — VM restart

If the VM restarted, the in-memory scheduler may have lost state:

1. Check `/drift` for recent swap phase transitions
2. Elixir/BEAM apps using `Quantum` or `Oban` cron typically recover automatically
3. If using a simple `Process.send_after` loop, the cron may need manual re-trigger

### Cause 4 — Resource exhaustion

1. Check VM memory usage via `/servers` or metrics
2. If the VM is at its memory limit, increase the VM memory allocation
3. Check if the cron job handles large datasets that could cause OOM

## Escalation

If the cron continues to fail after addressing the root cause, consider:

1. Adding explicit error handling and retry logic to the cron job
2. Adding monitoring/alerting for the cron's success metric (if available)
3. Moving the cron to an Oban job with built-in retry and durability
