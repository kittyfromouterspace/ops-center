# Error Rate Spike

**Symptom:** A service's error rate has spiked significantly above its baseline (>5x normal) in the last 5 minutes.

## Likely Causes

1. **Bad deploy.** A recent deployment introduced a regression.
2. **Infrastructure change.** Config, env vars, or resource limits changed.
3. **Upstream dependency failure.** Database, external API, or peer service is degraded.
4. **Load spike.** Increased traffic overwhelmed the service's capacity.

## Diagnostic Commands

```bash
# 1. View the finding's agent context for full stack context
# Navigate to /log-analysis and select the finding.

# 2. Check recent deploys for the affected service
# Navigate to /drift?project=<slug>

# 3. Check the error rate histogram in VictoriaLogs
curl -s "http://localhost:9428/select/logsql/hits?query=service:<slug> AND level:error&start=1h&step=5m" | jq .

# 4. Check the service's health across servers
# Navigate to /monitoring

# 5. Check database health
# Navigate to /monitoring — check Patroni and replication status
```

## Remediation

### Cause 1 — Bad deploy

1. Identify the deploy that preceded the spike from `/drift`
2. If the previous version was working, roll back via the project page:
   - Set `desired_version` to the last-known-good hash
3. Investigate the diff between the two versions for the root cause

### Cause 2 — Infrastructure change

1. Check if any Ansible playbooks were recently applied
2. Check if env vars changed (compare current env with previous via `/drift`)
3. Verify network connectivity between the service and its dependencies

### Cause 3 — Upstream dependency failure

1. Check the dependency's health on `/monitoring`
2. If the dependency is the database, check `/monitoring` for Patroni alerts
3. If the dependency is an external API, check its status page

### Cause 4 — Load spike

1. Check metrics for the service on `/monitoring`
2. If traffic is legitimate, consider increasing VM resources
3. If traffic is illegitimate, investigate and block the source

## Escalation

If the error rate spike persists and the root cause is unclear:

1. Use `/logs` to query the full error logs with `service:<slug> AND level:error`
2. Check surrounding services for correlated errors
3. Consider enrolling a more specific rule (e.g., `RepeatedIdenticalErrors`) to identify the pattern
