# Runbook: AppDegraded

**Alert:** `AppDegraded` (B-608, Pillar 1 of B-607) — a node that is BEATING but
self-reports it cannot make progress. `:warning` when some replicas of a project
are degraded (a peer still reads `ok`), `:critical` when **all** are (the whole
project is stalled). **Ships in shadow until 2026-08-01 — dashboard-only, does
not notify or page.**

## What it means

The in-VM heartbeat used to carry a hard-coded `health="ok"`: a node whose BEAM
is responsive and whose `heart` clock keeps ticking looked identical to a healthy
busy one — even when it could no longer do any work. That is the "mode B" wedge:

- **DB unreachable / pool exhausted** — the app can't check out a connection
  within the probe budget (the B-512/B-593 class: PgBouncer/leader path saturated).
- **Oban producer stalled** — owned queues have available jobs but nothing is
  executing (the B-594 class: a wedged producer / not-progressing indexer).

B-608 makes each node self-assess every heartbeat and post a real verdict —
`app_status` `"ok" | "degraded"` — with a compact `liveness` blob behind it
(`db_ok`, `db_probe_ms`, `producers_ok`, `owned_backlog`, `run_queue`,
`owned_running` per queue). This alert fires on `"degraded"`.

Only nodes carrying the B-608 liveness callback emit `app_status` at all (today:
`example_app`); everything else reports `nil` and never matches.

## OBSERVE-ONLY — this is a soak, not an action signal

The reconciler does **not** act on this verdict yet — that is B-610. Right now
the rule exists to **validate the signal**: does `:degraded` fire *when and only
when* a node is genuinely stuck? A busy-but-healthy reindex must read `:ok`; a
real pool-exhaustion / producer-stall must read `:degraded`. While in shadow it
raises a dashboard-visible Alert row but **never notifies**.

**During the soak, no operator action is required.** The job is to look at the
`consecutive_failures` and `liveness_by_server` on each fired alert and judge
whether it was genuine:

- **`consecutive_failures` = 1–2 then resolves** — a transient blip (a single
  slow `db_probe_ms` beat, a producer momentarily idle mid-swap). Expected noise;
  informs the graduation threshold.
- **`consecutive_failures` climbing and sustained** — a genuine wedge. This is
  the mode-B case B-609 (in-VM watchdog) and B-610 (reconciler) will act on.
- **Fires on every deploy/boot** — the rule deliberately does NOT exempt deploy
  windows (unlike `AppHeartbeatStale`); a fresh node warming its pool briefly
  reading `:degraded` is a false-positive class we WANT to measure, so the
  graduation threshold / B-610 boot-grace can account for it.

## Diagnose (when validating a fired instance)

The alert metadata carries `liveness_by_server` — read it first:

- `db_ok=false` or a high `db_probe_ms` → DB checkout is the problem. Check
  PgBouncer / the leader-following HAProxy on that host, and the leader's
  connection count (`cluster_status`; the read-replica proxy is B-596).
- `producers_ok=false` with `owned_backlog=true` → the Oban producer stalled with
  work waiting. Confirm in the VM:

```sh
ssh <host> "fusebox-ctl ssh <vm> -- /opt/app/bin/<app> rpc 'Oban.check_all_queues()'"
#   or inspect the owned_running counts vs available jobs for the node's queues.
```

- `run_queue` elevated (BEAM scheduler run queue) → the node is CPU-saturated
  (a reindex flood), which can legitimately slow a `db_probe` — weigh whether the
  verdict was a true stall or just load.

## Graduation (2026-08-01, or when the soak is conclusive)

When the soak shows `:degraded` is trustworthy, drop `shadow_until` (set it to
`nil`) so the rule moves to its declared `:notify` route. Do **not** wire
auto-remediation here — that is B-610 (reconciler consumes the verdict) and B-609
(in-VM watchdog), both gated behind their own flags with a boot-grace.

## See also

- `app-heartbeat-stale.md` — the *dead* app (kernel-up but not beating at all);
  this rule is the *beating-but-stuck* complement.
- B-607 (epic: verdict-driven wedged-node self-heal) / B-608 (this signal) /
  B-609 (in-VM watchdog) / B-610 (reconciler consumes the verdict)
- B-247 — the detection-before-auto-action discipline this soak follows.
