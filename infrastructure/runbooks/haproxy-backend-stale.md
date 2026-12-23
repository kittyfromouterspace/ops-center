# HAProxy backend stale (edge 5xx while the app is healthy)

**Symptom:** Alert `<domain> (<slug>) returns 503 at the edge while the app is
healthy — HAProxy is routing to a stale backend`. The project's replica is
`health: :ok` with a current `observed_ip`, but the public HTTPS probe gets a
gateway 5xx (502/503/504).

This is the 2026-06-03 stale-backend class: after a swap (new hash-derived VM
IP, old VM reaped) the loaded `haproxy.cfg` kept pointing at the **old, reaped
backend IP** → `be_<svc>/<NOSRV>` → 503, even though `replica_states.observed_ip`
already held the correct new IP. It hit cafemanager, blog, and ops_center the
same day. Distinct from `HAProxyDown` (which fires when the app itself is down);
here the app is up and the routing is wrong.

## Auto-remediation (B-634, graduated 2026-07-15)

For the **fusebox-authored tenant backends** (`:fusebox_authored_backends` —
blog, example_app, coding_agent, other_app, third_app), fusebox
now **self-heals** this class: after authoring `be_<slug>` it re-observes loaded
HAProxy (`show servers state`) and, if the backend points at no live VM, re-authors
(bounded) then escalates via `[:fusebox,:tenant_backend,:verify_failed]`. So this
alert should now clear within ~1 tick without a human for those slugs. If it does
NOT self-heal, check the escalation telemetry and the off-switch:
- **Off-switch:** `TENANT_BACKEND_VERIFY_MODE=shadow` (log only) or `disabled` in
  `/etc/fusebox/env` (`fusebox_tenant_backend_verify_mode` in Ansible), then
  restart fusebox. Use during triage if the verify itself misbehaves.
- **Deriver-authored** backends (anything NOT in the allowlist — new/uncut tenants)
  are covered instead by `HAPROXY_DIVERGENCE_RECONCILE=act` (B-625, ops_center).

## Likely Causes

1. **Reload didn't fire / didn't reach both servers.** `HAProxyDeriver` is
   authoritative and should re-assemble + reload on every tick, but a swap's
   reload may have missed one fusebox node (the 2026-06-03 asymmetry: server2
   correct, server1 stale).
2. **Duplicate `services.d` backend blocks (B-068).** Two files declaring the
   same `backend be_<svc>` make the assembled output ambiguous.
3. **ops_center's own self-swap (B-080 #2, still owed).** During an ops_center
   deploy the old in-VM deriver is reaped before the new one boots, so
   `be_ops_center` stays pinned at the reaped IP for ~2-3 min. (Host-side
   registration during the swap is the owed fix.)

## Diagnostic Commands

```bash
# What IP is the loaded backend pointing at, per server?
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "grep -A3 'backend be_<slug>' /etc/haproxy/haproxy.cfg"
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.12 \
  "grep -A3 'backend be_<slug>' /etc/haproxy/haproxy.cfg"

# What does the control plane think the live IP is?
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 6432 -U ops_center -d ops_center -x -c \
    \"SELECT p.slug, s.name, rs.observed_ip, rs.health, rs.last_heartbeat_at \
      FROM replica_states rs JOIN projects p ON p.id=rs.project_id \
      JOIN servers s ON s.id=rs.server_id WHERE p.slug='<slug>';\""

# Duplicate backend blocks?
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "grep -rl 'backend be_<slug>' /etc/haproxy/services.d/"
```

## Remediation

1. **Force a re-assemble + reload on both servers** — `HAProxyDeriver` should do
   this on its next tick; if it's wedged, restart ops_center's deriver or trigger
   a reconcile. Confirm the loaded `be_<slug>` IP now matches `observed_ip` on
   **both** servers and the reload actually took (`/usr/local/sbin/haproxy-reassemble`, which reassembles first).
2. **Duplicate blocks (cause 2):** remove the redundant `services.d` file so one
   canonical `backend be_<svc>` remains (B-068).
3. **Immediate hotfix:** edit the stale `haproxy.cfg` backend IP to match
   `observed_ip` and `systemctl reload haproxy` on the affected server (backups at
   `/etc/haproxy/haproxy.cfg.bak.*`). A correct deriver run won't fight a hotfix
   that already matches `replica_states`.

## Notes

- Backlog: [B-080](../../docs/backlog/B-080-haproxy-sync-propagate-on-swap.md).
- Rule: `OpsCenter.Monitoring.Rules.HaproxyBackendStale`. Cross-project
  (`MonitoringTick`, 1-min cadence). Ships in shadow until 2026-06-11, then
  `:notify`. Uses the external HTTPS probe (`PublicEndpointStatus`) — the Tier 2
  signal `HAProxyDown` deferred to.
- Complement of `HAProxyDown` (app actually down) and `AppDownVmPresent` (VM up,
  app /health failing). This one: app healthy, edge 5xx → routing/backend drift.
- The deeper owed half of B-080 is host-side `be_ops_center` registration during
  ops_center's own swap (the in-VM deriver can't fix its own outage window).
