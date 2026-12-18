# Monitoring Dispatch Stale

**Symptom:** `monitoring_dispatch_stale` (critical, page) — **no ops_center
node** has completed a full alert evaluate+dispatch cycle within the deadman
threshold (default 10 min, `config :ops_center, :dispatch_stale_threshold_ms`).

**What it means:** monitoring is BLIND. No alerts are being evaluated,
resolved, or notified — every other alert's silence is now meaningless. Treat
with the urgency of the worst alert that could be firing unseen.

## Why this exists (B-447)

From 2026-06-25 to 2026-07-02 MonitoringTick was silently dead: the DiskHigh
rule's unbounded metrics read hung every leader-executed tick (~500 discarded
Oban jobs/day), while standby ticks completed as no-ops — so Oban's `completed`
counts looked healthy. Alert rows froze mid-state, resolved conditions never
cleared, and `PoolReservationPressure` — the rule that would have preempted the
ENOSPC that triggered the investigation — never fired. Nothing paged. This
deadman is emitted by `Monitoring.DispatchWatchdog`, independent of the tick's
evaluate path, so frozen monitoring pages instead of looking green.

## Update — the clock is cluster-wide, so this alert is trustworthy again (B-875)

**Before 2026-08-02 this alert fired roughly daily on a completely healthy
fleet.** If you are reading historical instances, most of them were false.

The watchdog kept its clock in node-local `:telemetry` state, which was correct
while only the leader dispatched. **B-831 removed the leader gate from
`MonitoringTick`** so whichever node dequeues does the work — after which the
leader's clock advanced only on the ticks the leader happened to win, and a
~10-minute run won by the other node read as total silence. Observed 2026-08-02:
CRITICAL at 07:54:13 claiming no dispatch since 07:44:04, while alerts were
notified at 07:48:05 and resolved at 07:51:04 and 07:52:03.

`MonitoringTick` now upserts `monitoring_dispatch_state` after `dispatch/1`
returns, and the watchdog reads that row. **Which node ran the tick no longer
affects the alert at all**, so "the standby is winning the dequeue race" is no
longer a cause — do not spend time on it.

Deliberately NOT keyed on `oban_jobs.completed_at`: B-447 exists because Oban
completion counts looked healthy while zero alerts were evaluated. The row is
written after dispatch returns, so a hung or discarded tick cannot advance it.

## Update — the dual-leader gap is eliminated (B-491)

Two things changed after the 2026-07-08 recurrence, so the OLD "restart to
realign the two leaders" step below is gone:

- **Leadership can no longer diverge.** `Monitoring.LeaderElection.leader?/0`
  now returns `Oban.Peer.leader?(Oban)` — the same `Oban.Peers.Global` peer Oban
  uses to schedule the cron. "The node allowed to dispatch" and "the peer
  leader" are one election, not two, so the old `:global`-vs-Oban gap (ticks
  completing on the non-leader while the real leader never dispatched) cannot
  happen. (The tick's own `leader?()` guard was later REMOVED entirely by B-831 —
  it never provided exclusivity, Oban does, and it was discarding five ticks in
  six. Leadership is still read there, but only to log.)
- **The alert auto-resolves.** `DispatchWatchdog` keys submit/resolve on the
  PERSISTED alert (`Monitoring.alert_active?(:monitoring_dispatch_stale)`), not a
  node-local `stale?` flag, so a freshly-promoted leader resolves an alert a
  prior leader raised once it observes fresh dispatch — **no manual
  `resolve_alert_type` rpc**. The page clears on its own within one ~60 s check
  cycle after dispatch resumes.

So `monitoring_dispatch_stale` now means **no node's tick is completing** — a
hung/slow rule (B-447) or a blocked `dispatch/1`. Not a leadership mismatch
(B-491), and not which node dequeued (B-875).

## Diagnosis

```bash
# 0. FIRST: what does the deadman actually see? This is the row it keys on.
#    `dispatched_at` older than the threshold = genuine silence.
#    Fresh `dispatched_at` while the alert is up = the watchdog is not reading
#    it (a bug — B-875 is exactly this class), NOT a dispatch problem.
#    `node_name` alternating between ticks is NORMAL and not a fault.
ssh -p 22 root@203.0.113.15 \
  "sudo -u postgres psql -d ops_center -c \"select dispatched_at, node_name, \
   findings_count, now() - dispatched_at as age from monitoring_dispatch_state\""

# 0b. If dispatch is running but the row is stale, the WRITE is failing, not
#     dispatch. MonitoringTick logs this at ERROR without failing the tick:
#     → grep the app logs for "dispatch completed but recording it failed"

# 1. Is the tick hanging? Discarded-with-empty-errors + stuck executing rows
#    are the hang signature (max_attempts=1 + Lifeline rescue).
ssh -p 22 root@203.0.113.15 \
  "sudo -u postgres psql -d ops_center -c \"select attempted_by[1], state, count(*), max(attempted_at) \
   from oban_jobs where worker like '%MonitoringTick%' and attempted_at > now() - interval '2 hours' \
   group by 1,2 order by 1,2\""

# 2. Any rule_evaluate_timeout alerts naming the offender? (B-447 gives each
#    hanging rule its own alert instead of wedging the tick.)
#    → active_alerts MCP tool, alert_type = rule_evaluate_timeout

# 3. Are ticks completing ANYWHERE? Post-B-875 it does not matter which node —
#    a tick on either node does the full work and advances the row in query 0.
#    The failure shape that matters is a tick STUCK executing (query 1), i.e. a
#    rule or dispatch hang (B-447).
#
#    NOTE: "ticks completing only on the standby" is NOT a fault and no longer
#    causes this alert. B-831 made every dequeued tick do the work; B-875 stopped
#    the deadman caring who ran it. Earlier revisions of this runbook told you to
#    chase it — that advice was wrong and produced the daily false page.

# 4. Run one evaluation by hand on the leader with a budget:
#    Task.yield(Task.async(fn -> OpsCenter.Monitoring.evaluate_cross_project() end), 60_000)
```

## Remediation

- **Hanging rule** (a `rule_evaluate_timeout` alert names it): see
  `rule-evaluate-timeout.md`. The per-rule budget should already contain it;
  if the tick still wedges, something is blocking outside `evaluate_rules/2`
  (e.g. `dispatch/1` itself stuck on the DB — check PgBouncer/leader health).
- **Dual-leader gap** — no longer possible (B-491): `leader?/0` follows the Oban
  peer. (No restart-to-realign step anymore.)
- **Ticks completing only on the standby** — not a fault, and since B-875 not a
  cause of this alert either. Ignore it.
- **Fresh `monitoring_dispatch_state` while the alert is up** — dispatch is
  healthy and the deadman is misreading it. That is a bug in the watchdog, not an
  incident: capture the row + the alert's `last_dispatch_at` metadata and file it.
  This was the entire content of B-875.
- **`monitoring_dispatch_stale` auto-resolves** (B-491) once the leader
  dispatches again — do NOT rpc `resolve_alert_type` for it; if it hasn't
  cleared within ~1 min of confirmed fresh dispatch, that itself is a bug. Other
  stale alert rows left over from an outage window can still be resolved by hand
  via `OpsCenter.Monitoring.resolve_alert_type(:<alert_type>)` once the condition
  is verified clear.

## Related

- B-447 (incident + fix), `rule-evaluate-timeout.md`, `reconciler-silent.md`
  (the sibling deadman for the reconciler loop), B-118 (external deadman for
  total ops_center death — this watchdog shares fate with the node itself).
