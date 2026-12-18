# Rule Evaluate Timeout

**Symptom:** `rule_evaluate_timeout` alert naming a monitoring rule (the alert's
`service_name` is the rule's short name, e.g. `disk_high`). That rule's
`evaluate/0` blocked past its per-rule budget (default 15s,
`config :ops_center, :rule_evaluate_timeout_ms`) and was killed by
`Monitoring.evaluate_rules/2`.

**What it means:** the conditions that rule watches are NOT being evaluated —
a monitoring blind spot. The rest of the tick still ran (that is the point of
B-447): other rules evaluated, alerts dispatched and resolved normally.

## Why this rule exists (B-447)

Before the per-rule budget, one hanging rule wedged the entire `MonitoringTick`:
`safe_evaluate` guarded crashes but not hangs, so from 2026-06-25 to 2026-07-02
ALL alert evaluation/resolution/notification was silently dead (~500 discarded
ticks/day; alert rows frozen). The offender was `DiskHigh` doing an unbounded
`Ash.read(Metric)` over a 1.24M-row table. This alert makes the failure mode
visible and contained instead of silent and total.

## Diagnosis

1. The alert metadata carries `rule` and `timeout_ms`. Read the rule module
   (`lib/ops_center/monitoring/rules/<service_name>.ex`) and look for:
   - an unbounded read (`safe_read(Resource)` / `Ash.read` with no filter or
     limit against a large table — the DiskHigh class);
   - an HTTP/RPC call without `receive_timeout` / `:rpc` timeout;
   - a `GenServer.call` with `:infinity` to a busy process.
2. Check whether the underlying table/endpoint recently grew or degraded
   (e.g. metrics retention broken → table bloat makes a formerly-fast scan
   slow).
3. Reproduce on the leader ops_center VM (exec_key SSH + `bin/ops_center rpc`):
   run the rule's `evaluate/0` inside `Task.yield/2` with the same budget.

## Remediation

- Fix the rule so the work is bounded (push filters into the query, add
  timeouts to network calls). The alert auto-resolves on the first tick where
  the rule returns within budget.
- If the rule is temporarily unfixable, its blast radius is already contained —
  but treat the blind spot with the urgency of the alerts it can no longer
  raise.

## Related

- B-447 (the incident + fix), `monitoring-dispatch-stale.md` (the deadman for
  the whole dispatch path), B-443 (`ProjectMonitor` `:undef` — the per-project
  half of the same "monitoring silently dead" surface).
