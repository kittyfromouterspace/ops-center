# Fusebox RPC Failures

**Symptom:** Fusebox RPC call failure rate exceeds threshold (burn rate > 6× over 30 min).

## Likely Causes

- WireGuard (`wg0`) connectivity issue between bare-metal hosts
- Fusebox node unreachable or crash-looping on target host
- Specific function timeout (e.g. `start_vm_for_version` taking > 90s)
- Fusebox process overloaded (too many concurrent RPCs)
- Transient Patroni / PgBouncer blip causing cascading timeouts

## Diagnostic Commands

```bash
# Check Fusebox status on both servers
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h 'systemctl is-active fusebox'
done

# Check wg0 connectivity
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    'ping -c 2 -W 2 10.80.2.1 2>&1 || ping -c 2 -W 2 10.80.1.1 2>&1'
done

# Tail Fusebox logs for RPC errors
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  'journalctl -u fusebox -n 50 --no-pager | grep -iE "rpc|timeout|error"'

# Check Fusebox node list (from an ops_center VM)
fusebox-ctl eval "Node.list()"
```

## Remediation

1. **If wg0 is down:** `systemctl restart wg-quick@wg0` on the affected host.
2. **If Fusebox is down:** `systemctl restart fusebox` on the affected host.
3. **If Fusebox is crash-looping:** Check logs for file corruption or missing modules (see [atomic bare-metal deploy](./../backlog/B-027-atomic-bare-metal-deploy.md)).
4. **If a specific function times out:** Consider increasing the timeout in manifest §3.4 or investigate why the primitive is slow.

## Escalation

If RPC failures persist beyond 15 minutes: page the maintainer. The reconciler will stall — no VM swaps will complete until the RPC path is restored.
