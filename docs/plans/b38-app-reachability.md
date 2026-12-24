# B-38: deployment_status must not hide an unreachable app

## Problem

On 2026-12-23 a replica booted with the wrong address. The host's app probe
read `no_ip`, the app never sent an in-VM heartbeat, and the replica never
joined its HAProxy backend. For about 10 minutes, `deployment_status` showed
`converged: true, health: ok`.

`health` is the fusebox pump: is the VM process alive. The app-side signals
are `app_last_heartbeat_at` and `app_probe_status`/`app_probe_at`, but
`deployment_status` doesn't return them. `AppHeartbeatStale` exempts a
replica that has never posted an app heartbeat ("pump-only"), so no alert
fired either. That was exactly this case.

## Fix

1. New `OpsCenter.Domain.AppReachability.reachable/2` (pure), taking a replica
   and `now`:
   - `true`: the app heartbeat is fresh (≤ 300 s), or the host probe read `ok`
     and that reading is fresh (≤ 180 s, the reconciler's probe age);
   - `false`: no fresh app heartbeat, and a fresh probe read `no_ip`,
     `unreachable` or `http_error`;
   - `nil`: no fresh evidence either way (older fusebox, prober off, stale
     readings).
2. `deployment_status` rows add `app_last_heartbeat_at`, `app_probe_status`
   and `app_reachable`. `converged` and `health` keep their meaning, because
   other callers and rules read them. The tool description says to read
   `app_reachable` before calling a replica serving.
3. `AppHeartbeatStale.app_dead?/4` gains a second case: a kernel-up,
   version-converged replica with a nil app clock and a fresh probe reading
   of `no_ip` or `http_error`. `unreachable` is left out: a worker without
   an HTTP listener reads `unreachable` and is healthy. The deploy exemption
   for these replicas has no 30-minute bound, because there is no app clock
   to measure from. The finding's message says the app never reported and
   gives the probe reading.

The /drift row the ticket mentions is left out of this change. The alert and
the deployment_status field cover the operator's view. A drift row needs a
drift kind of its own and is a follow-up if the alert proves too coarse.

## Tests (first, failing)

- AppReachability: one test per branch, plus the freshness boundary.
- FleetStatus deploy_status (DB): a converged replica with probe `no_ip` and
  no app heartbeat reads `app_reachable: false`; with a fresh heartbeat it
  reads `true`.
- AppHeartbeatStale:
  - nil clock with fresh `no_ip` → dead;
  - nil clock with `unreachable` → not dead;
  - nil clock with a stale `no_ip` reading → not dead;
  - nil clock with probe `ok` → not dead;
  - findings for a nil-clock replica don't crash, and the message names the probe.
