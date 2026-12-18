# Reconciler Divergence

**Alert:** The reactive Loop and Oban ShadowRun disagree on what decision
to make for a project-server pair.

> **B-368 (2026-06-23): this alert is now deploy-suppressed.** A swap in flight
> (or ended within the last 5 min) makes the two paths sample a moving
> transition at different instants, so they legitimately disagree
> (`:swap_reap_old` vs `:converged`, etc.) for the whole swap window — which
> routinely outlasts the 2-min disagreement threshold. The detector now
> excludes any `{project_id, server_id}` with an open (or recently-ended)
> `SwapAttempt` and resets its disagreement clock. **So if this alert fires, it
> is a genuine steady-state disagreement on a pair that is NOT mid-swap** — the
> §5.1 #14 condition, worth investigating per the steps below (not deploy
> churn). Mirrors the in-swap deflection `SchemaMigrationsLagging` (B-103) and
> `BootTokenStuck` (B-132) already use.

## Check

1. Query the `OpsCenter.Monitoring.ReconcilerDivergenceDetector` state:
   ```
   :sys.get_state(OpsCenter.Monitoring.ReconcilerDivergenceDetector)
   ```
   Look for `disagreements` map.

2. Check the ShadowRun logs for the pair:
   ```
   grep "ReconcilerShadowRun" log/last.log | grep <project_id>
   ```

3. Check Loop logs:
   ```
   grep "Reconciler.Loop" log/last.log | grep <project_id>
   ```

## Fix

1. Restart the Loop GenServer:
   ```
   Supervisor.terminate_child(OpsCenter.Monitoring.Supervisor, OpsCenter.Monitoring.ReconcilerWatchdog)
   ```
   Or restart the full process:
   ```
   Process.exit(Process.whereis(OpsCenter.Reconciler.Loop), :kill)
   ```

2. If the ShadowRun is lagging, check Oban queue:
   ```
   Oban.config()
   ```
   Replay the ShadowRun job for the stuck pair.

3. If stale DB reads are suspected, verify no replica is lagging on the
   `swap_attempts` or `intents` tables.

## Escalation

If both paths converge individually but disagree on the same data,
the problem is upstream (DB consistency, Fusebox API drift). Contact
the on-call engineer.
