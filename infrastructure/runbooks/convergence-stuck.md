# Convergence Stuck

**Symptom:** A project has an open `SwapAttempt` whose `last_phase_at` is older than **the budget the reconciler allows that phase**. The phased VM swap is not progressing.

> **Read the budget in the alert message first (B-778).** The finding names it:
> `example_app: server5:swap_drain (66m/62m budget)`. The threshold is no longer a
> flat 10 minutes — it is derived from the reconciler's own knob for that phase,
> so the alert and the actuator can never disagree about what "stuck" means:
>
> | phase | budget |
> |---|---|
> | `swap_drain` on a `drain_when_idle` project (example_app, build_agent) | `max_drain_seconds` (default 3600 s) + 120 s force-reap grace |
> | `swap_health_check_new` | `health_check_grace_seconds` + 120 s, floored at 600 s |
> | any phase with a non-nil `error` | 600 s flat — a failing phase is not a budgeted hold |
> | everything else | 600 s flat |
>
> **This changes what the page means for a drain.** Pre-B-778 a `drain_when_idle`
> project sitting in `swap_drain` paged at 10 min while the reconciler was happily
> counting down against 60. If you now see `swap_drain` in a page, the reconciler's
> own force-reap deadline has already passed and did NOT fire — so investigate the
> **Loop and the SwapLedger converger**, not the drain. See Cause 6.

> **Two known-stale things in the commands below**, not yet corrected (they predate
> B-012 and the server1/2 decommission): swap state lives in **`swap_attempts`**
> (`phase`, `target_version`, `error`, `last_phase_at`), not in `replica_states.swap_*`,
> which no longer has those columns; and use your current compute hosts and SSH port.

## Likely Causes

1. **Swap target mismatch.** `swap_target_version` points to a hash that no longer exists on disk (stale residual from a prior swap).
2. **VM start failure.** `swap_start_new` failed and the error was written to `last_swap_error`; the phase is stuck at `:swap_start_new`.
3. **Health check failure.** New VM starts but `/health` fails; phase is `:swap_health_check_new` or `:swap_rollback`.
4. **HAProxyDeriver not flipping.** Phase is `:swap_wait_haproxy` but the deriver hasn't registered the new backend.
5. **Actuator RPC timeout.** Fusebox node was unreachable during the swap; the reconciler retries every tick but the RPC keeps timing out.
6. **Force-reap did not land** (`swap_drain` on a `drain_when_idle` project). The outgoing VM never reported `drain_safe`, the reconciler's `max_drain_seconds` deadline passed, and the force-reap that should have followed did not happen. Since B-778 this is the *only* way a drain reaches a page, so treat it as a Loop/converger problem rather than a slow drain.

## Diagnostic Commands

```bash
# 1. See current swap state for the project
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 6432 -U ops_center -d ops_center -x -c \
    \"SELECT s.name, rs.swap_phase, rs.swap_target_version, rs.last_swap_error, rs.last_swap_phase_at \
      FROM replica_states rs \
      JOIN projects p ON p.id=rs.project_id \
      JOIN servers s ON s.id=rs.server_id \
      WHERE p.slug='<slug>' ORDER BY s.name;\""

# 2. Does the target artifact exist on disk?
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "ls /var/lib/firecracker/artifacts/<slug>/<target-short-hash>* 2>&1"

# 3. Is the VM running?
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "fusebox-ctl list | grep <slug>"

# 4. Check the reconciler decisions for this (project, server) pair
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 6432 -U ops_center -d ops_center -x -c \
    \"SELECT decision, reason, actuator_outcome, actuator_error, inserted_at \
      FROM reconciler_decisions \
      WHERE project_id=(SELECT id FROM projects WHERE slug='<slug>') \
      ORDER BY inserted_at DESC LIMIT 5;\""

# 5. Fusebox peer health
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 6432 -U ops_center -d ops_center -c \
    \"SELECT server, status, checked_at FROM peer_health_snapshots ORDER BY server;\""
```

## Remediation

### Cause 1 — Stale target version

Clear the residual and let the reconciler start a fresh swap:

```sql
UPDATE replica_states
SET swap_phase='idle', swap_target_version=NULL, last_swap_error=NULL
WHERE project_id=(SELECT id FROM projects WHERE slug='<slug>');
```

### Cause 2 — VM start failure

Read `last_swap_error`. Common failures:
- `:timeout` on `start_vm_for_version` → host disk pressure or image bloat. Check `fusebox-ctl host-resources`.
- `:image_not_found` → artifact wasn't distributed. Trigger distribution manually or wait for the actuator's self-heal.

Check the VM's serial console for boot-level errors:
```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "fusebox-ctl logs <slug>-<short-hash> --lines 50"
```

### Cause 3 — Health check failure

The new VM is running but unhealthy. Check its logs:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "fusebox-ctl ssh <slug>-<short-hash> 'journalctl -u <slug> --no-pager -n 20'"
```

### Cause 4 — HAProxyDeriver stuck

Check deriver mode and logs:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "curl -s http://localhost:4000/admin/metrics | grep haproxy_deriver"
```

If mode is `:disabled` or `:shadow`, flip to `:authoritative` via env var `HAPROXY_DERIVER_MODE=authoritative`.

### Cause 5 — RPC timeout

See `fusebox-peer-unreachable.md` runbook. Restore mgmt VXLAN or restart the Fusebox node.

### Cause 6 — Force-reap did not land (drain_when_idle in `swap_drain`)

The reconciler holds `swap_drain` while `drain_when_idle?` and `not drain_safe?`, then
force-reaps once `max_drain_seconds` elapses (`reconciler.ex`, the `:swap_drain` branch).
Reaching this page means that force-reap did not happen. Check, in order:

1. **Is the attempt genuinely still open?** Compare `SwapAttempt.target_version` against
   `intent.desired_version`. If the replica already reports `observed_version == target`,
   this is an orphaned ledger row — the B-638 `SwapLedger` converger should have abandoned
   it. Confirm it is authoritative (`SWAP_LEDGER_CONVERGER_MODE`) and check its log.
2. **Is the Loop alive and dispatching?** A wedged `Reconciler.Loop` stops advancing every
   phase, not just this one — look for other projects holding phases too.
3. **Is `stop_vm_for_version` failing?** `SwapAttempt.error` would be set, in which case
   the budget already collapsed to the flat 600 s and this is really Cause 2.

Do **not** raise `MAX_DRAIN_SECONDS` to silence this — the alert follows that knob, so
raising it moves the page out with it and hides the real fault.

## Escalation

If the swap is genuinely stuck and you need users to get the *old* version back immediately, pause the project intent:

```sql
UPDATE project_intents SET paused=true
WHERE project_id=(SELECT id FROM projects WHERE slug='<slug>');
```

This stops the reconciler from retrying the broken swap. Fix the root cause, then resume.
