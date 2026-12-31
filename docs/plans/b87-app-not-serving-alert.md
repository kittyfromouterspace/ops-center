# B-87: alert when an HTTP app stops answering although its VM is up

## Problem

Nothing names an app that has stopped answering HTTP while its VM runs and its
in-VM heartbeat is fresh or was never sent:

- `AppHeartbeatStale` judges the in-VM heartbeat. A fresh heartbeat is never
  dead. The PHP and Node runtimes send it from their own loop, which keeps
  running when the web server is gone. A static site that ships its own start
  script may send none at all; for a missing heartbeat the rule fires only on
  a host probe of `no_ip` or `http_error` (B-38), and a dead web server reads
  `unreachable`.
- `AllReplicasDown` looks at the VM process only.
- `HAProxyDown` needs the external prober, which an install may not run.
- `HaproxyBackendStale` fires only when every replica is out, and describes a
  routing fault.
- The per-project health row is not an alert source.

So one replica that stops serving is silent, and all replicas not serving
gives at best a "stale backend" notice.

The host already knows. `Fusebox.AppLivenessProbe` asks each local VM's app
for `/health` every 30 s on the VM's own port and reports `ok`, `http_error`,
`unreachable` or `no_ip` on the pump heartbeat
(`ReplicaState.app_probe_status`, `app_probe_at`).

## Fix

New rule `OpsCenter.Monitoring.Rules.AppNotServing` (`app_not_serving`,
category availability, route notify, SLO A).

A replica counts as not serving when all of these hold:

- the VM is up: `health == :ok` and the pump heartbeat is at most 120 s old;
- its placement serves HTTP (`Placements.http_serving?/3`), so workers
  without a listener stay quiet;
- the host probe reading is current (`AppReachability.probe_fresh_seconds/0`)
  and is `unreachable`, `http_error` or `no_ip`;
- `AppHeartbeatStale` does not already own the case: the in-VM heartbeat is
  fresh (at most 300 s old), or it was never sent and the probe reads
  `unreachable`. A stale heartbeat, and a missing one with `no_ip` or
  `http_error`, stay with `AppHeartbeatStale`, so there is one alert per
  condition.

Left out:

- paused projects;
- projects with a swap open or ended less than 5 minutes ago (a starting app
  does not answer yet);
- `http_error` for a project whose `health_path` is not `/health`: the host
  probe asks `/health` only, so a 404 there says nothing about the app.

One finding per project, `scope_key` the project slug. The message says how
many replicas are affected ("1/2" or "ALL 2") and the probe reading.

### Short outages

`ReplicaState` holds only the latest reading, so the rule cannot see how long
the app has been silent. A restart for a config change makes one or two
readings fail. The finding is therefore always `:warning` with
`notify_grace_seconds/0` of 180: it is on the board at once and notifies only
when it is still there three minutes later. (`:critical` would notify on the
first failed reading.) A "since when" on the probe reading would allow a
critical tier for "all replicas"; that is a follow-up.

## Tests (first)

`test/ops_center/monitoring/rules/app_not_serving_test.exs`, pure functions
plus one `evaluate/0` test against the database:

1. fresh heartbeat, probe `unreachable`: not serving.
2. no heartbeat ever, probe `unreachable`: not serving.
3. probe `ok`: serving. No finding for a healthy app.
4. stale probe reading, VM down, stale pump: not judged.
5. stale heartbeat, and missing heartbeat with `no_ip`/`http_error`: left to
   `AppHeartbeatStale`.
6. `http_error` with a custom health path: not judged.
7. findings: one per project, "ALL" when every replica fails, quiet for
   paused and deploying projects, always `:warning`.
8. `evaluate/0`: an HTTP project with a fresh-heartbeat replica that reads
   `unreachable` yields a finding; a healthy one and a heartbeat-strategy
   worker reading `unreachable` do not.
9. rule metadata: notify, grace 180, runbook exists.

## Also

- Runbook template `infrastructure/runbooks/app-not-serving.md`.
- `Alert` `alert_type` list, `Monitoring.Category`, `Monitoring.Registry`.
