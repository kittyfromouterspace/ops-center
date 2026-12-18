# Boot token stuck (first secret bootstrap not completing)

**Symptom:** Alert `boot token unconsumed for <age>s on <slug>/<server> (vm <vm_name>)`.
A freshly-started VM has not completed its first secret bootstrap — its
`VmBootToken` is still `consumed_at: nil` more than 10 minutes after the VM was
first issued a token, and the token belongs to the project's current
`desired_version`.

In normal operation a VM consumes its token within seconds of boot. A sustained
unconsumed token means the in-VM `OpsCenter.Runtime.Secrets.bootstrap()` cannot reach
OpsCenter to fetch its env bundle, so the app never gets its secrets.

## Why this isn't always self-correcting

B-069's `BootTokenRefresher` (Oban `*/1`) keeps an unconsumed token *alive*
(rotating it) for a VM that Fusebox still reports running, so the VM self-heals
once the dependency recovers. Two cases this alert surfaces:

1. **Dependency still down.** The OpsCenter front door / a network path
   (hairpin, WireGuard, PgBouncer) is down, so even a live token can't be
   consumed. The refresher is doing its job; the alert says "the outage is
   ongoing." Fix the dependency and the VM bootstraps on its next heart cycle.
2. **VM not present / dead.** The VM crash-looped to death (no `firecracker`
   process), so Fusebox reports no heartbeat and the refresher correctly does
   **not** refresh it — its token will expire. The VM needs a restart, not a
   token.
3. **Token row gone (401 `invalid_token`).** The app bootstrapped long ago and
   its consumed row — the credential it re-presents on every BEAM restart — no
   longer exists, so the restart 401s for ever. Until B-1549 (2026-09-14) the
   pruner deleted every consumed row a day after issue; this is how example_app
   ingest/build/compute sat dead ~11 h. Now self-healing twice over (B-339):
   `BootTokenRefresher` mints + pushes a fresh token for a present VM whose app
   had heartbeated and has no token row, and `apply_config` stages one before its
   in-place restart. This alert does NOT fire for this case (no unconsumed row
   exists) — it surfaces as `app_heartbeat_stale`.

## Diagnostic Commands

```bash
# Run on the Patroni LEADER (server4 at time of writing — confirm with
# `patronictl list` or the cluster_status MCP tool).
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.14

# Every token for a VM, any state. No row at all for a running VM = case 3.
sudo -u postgres psql -p 5432 -d ops_center -c \
  "SELECT server_name, vm_name, status, consumed_at IS NOT NULL AS consumed, issued_at, expires_at
     FROM vm_boot_tokens WHERE vm_name = '<vm_name>' ORDER BY issued_at;"

# Stuck unconsumed tokens (cases 1 and 2).
sudo -u postgres psql -p 5432 -d ops_center -c \
  "SELECT slug, server_name, vm_name, inserted_at, expires_at, status
     FROM vm_boot_tokens WHERE consumed_at IS NULL AND status = 'active' ORDER BY inserted_at;"

# Is the VM actually running on its host? (fusebox-ctl runs on the VM's host)
fusebox-ctl list | grep <vm_name>

# The in-VM bootstrap error — read it in the VM, not the host:
#   fusebox-ctl ssh <vm_name> 'tail -n 40 /tmp/app/log/erlang.log.1'
# 401 invalid_token = row gone (case 3). 410 expired / disabled = row present.
# 503 / :failed_connect = OpsCenter unreachable (case 1).
```

## Remediation

1. **Dependency down (case 1):** restore the failing dependency (front door
   HAProxy, hairpin nftables rule, PgBouncer, WireGuard). Once OpsCenter is
   reachable from the VM, the next heart-driven bootstrap consumes the
   (refresher-kept-alive) token and the VM serves. No token surgery needed.
2. **VM dead (case 2):** restart it so a fresh boot retries bootstrap —
   `fusebox-ctl stop <vm>` then let `HeartbeatWatchdog` mark the replica `:down`
   (or toggle `ProjectIntent.paused`) so the reconciler issues `swap_start_new`.
3. **Row gone (case 3):** wait one refresher tick (~1 min) and re-read the token
   query — a fresh `active` row should appear and turn `consumed` on the next heart
   attempt. If none appears, the VM is not `present` (stale pump) or never
   heartbeated; `fusebox-ctl stop <vm>` and the reconciler recreates it with a
   fresh token.
4. **Manual override (rarely needed):** the refresher should keep the token
   alive, but if you must, extend it directly:
   `UPDATE vm_boot_tokens SET expires_at = now() + interval '30 minutes' WHERE vm_name='<vm>' AND consumed_at IS NULL;`
   — only effective if the app is actually re-attempting (a beam is running).

## Notes

- Backlog: B-069 (refresher), B-1549 (pruner kept deleting consumed rows), B-339 (mint when the row is gone). The backlog lives in the ops_center MCP, not `docs/backlog/`.
- Rule: `OpsCenter.Monitoring.Rules.BootTokenStuck`. Cross-project
  (`MonitoringTick`, 1-min cadence). Ships in shadow (dashboard-only) until
  2026-06-10, then routes `:notify`.
- The trap itself is closed by `BootTokenRefresher` (B-069); this rule is the
  visibility layer (manifest §1.6). Pairs with B-072 (`AppDownVmPresent`) — a
  present VM whose app /health is down.
- Uses `inserted_at` (not `issued_at`) so the refresher's rotation doesn't reset
  the age.
