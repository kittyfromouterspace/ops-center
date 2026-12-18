# Connection Failure

**Symptom:** A service is experiencing connection failures (connection refused, timeout, pool exhaustion) at >5 occurrences in 5 minutes.

## Likely Causes

1. **Target service down.** The service the application connects to (database, Redis, peer service) is not running.
2. **Connection pool exhaustion.** The pool is too small for the current concurrency.
3. **Network/firewall change.** A recent change broke network connectivity between services.
4. **DNS resolution failure.** The target hostname is not resolving correctly.

## Diagnostic Commands

```bash
# 1. View the finding for error types and agent context
# Navigate to /log-analysis and select the finding.

# 2. Check if the target service is running
# Navigate to /vms and filter by the target service's project slug.

# 3. Check the error type breakdown (from finding metadata)
# connection_refused — target not listening
# timeout — target slow or unreachable
# pool_exhaustion — too many concurrent connections

# 4. Test connectivity from the VM
# SSH into the VM and test the connection:
#   nc -zv <target_host> <target_port>

# 5. Check if nftables rules changed
# Navigate to /host-security — check for config drift alerts
```

## Remediation

### Cause 1 — Target service down

1. Check the target service's health on `/drift`
2. If the target VM is down, check `/monitoring` for related alerts
3. Restart the target VM if needed via `/vms`

### Cause 2 — Connection pool exhaustion

1. Check the application's pool size configuration
2. Compare pool size against current concurrency (web workers + background jobs)
3. Increase the pool size to accommodate peak concurrency
4. Rule of thumb: pool_size >= web_concurrency + background_job_concurrency + 2

### Cause 3 — Network/firewall change

1. Check `/host-security` for any config drift alerts
2. Verify nftables rules allow traffic between the services
3. Check if WireGuard or VXLAN interfaces are up on both servers

### Cause 4 — DNS resolution failure

1. Check if the target hostname resolves from inside the VM
2. Verify DNS configuration in the VM's env file
3. Check if systemd-resolved is running on the host

## Escalation

If connection failures persist and the cause is unclear:

1. Check `/logs` for the full error traces: `service:<slug> AND (level:error) AND (_msg:~"connection" OR _msg:~"timeout")`
2. Check both the source and target service's metrics
3. If the failure is between VMs on different servers, check WireGuard tunnel status
