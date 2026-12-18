# Repeated Identical Errors

**Symptom:** The same error message is repeating (>10 occurrences in 5 minutes), indicating a stuck state rather than a transient failure.

## Likely Causes

1. **Stuck retry loop.** The service keeps retrying a failing operation without backoff or circuit breaking.
2. **Persistent bad state.** A database record, config value, or external resource is in an invalid state that every request hits.
3. **Resource exhaustion.** Connection pool, file descriptors, or memory is exhausted and every new request fails the same way.
4. **Bad deploy.** New code has a bug that triggers on every request path.

## Diagnostic Commands

```bash
# 1. View the finding for the exact error pattern and agent context
# Navigate to /log-analysis and select the finding.

# 2. Search the codebase for the error message
# The finding's "Suggested Fix" section identifies the source location.

# 3. Check if the error started after a recent deploy
# Navigate to /drift?project=<slug> and compare deploy timestamps.

# 4. Check VictoriaLogs for the error's first occurrence
curl -s "http://localhost:9428/select/logsql/query?query=service:<slug> AND _msg:~'<error_pattern>'&start=24h&limit=50" | jq -r '._msg' | tail -1
```

## Remediation

### Cause 1 — Stuck retry loop

1. Identify the retrying code path from the error message
2. Add exponential backoff or circuit breaking
3. If the underlying issue is resolved, the retries will succeed and the loop breaks

### Cause 2 — Persistent bad state

1. Identify what state the error references (missing record, invalid config, etc.)
2. Fix the state directly (restore the record, correct the config)
3. The errors should stop immediately after the state is corrected

### Cause 3 — Resource exhaustion

1. Check VM metrics for the affected service
2. Restart the VM if the pool is exhausted and won't recover
3. Increase resource limits (pool size, file descriptor limit) for long-term fix

### Cause 4 — Bad deploy

1. Roll back to the previous version via `/drift`
2. The errors should stop immediately after rollback
3. Fix the bug in the new version before re-deploying

## Escalation

If the repeated error is in a critical path and the service is degraded:

1. Consider pausing the project via `/drift` to stop traffic
2. Roll back to the last known-good version
3. Investigate with full logs at `/logs`
