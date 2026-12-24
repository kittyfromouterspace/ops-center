# B-42: cron check-ins (kind C)

Phase 2 of [cron-design.md](cron-design.md). Apps that schedule their own
jobs (an in-app scheduler, a queue's repeatable jobs) report each run, and
OpsCenter alerts when a report is late or says the run failed.

## Model

- `Cron.kind` gains `:checkin`. A check-in cron has `schedule`, `timezone`
  and a new `grace_s` (default 900, 60..86400): how long after a slot a
  `success` may arrive. `path` becomes optional; it stays required for
  `:http`, and a check-in cron has none.
- `CronTick` never runs a check-in cron. It still advances the cursor, so
  `CronMissed`'s "scheduler behind" shape stays quiet for it.
- `CronRun.trigger` gains `:checkin`. One row per (cron, slot): `start`
  makes it `running`, `success` `succeeded`, `fail` `failed`. Pings are
  idempotent through the existing (cron, slot, trigger) identity.
- Slot of a ping: the newest slot at or before now + 60 s (a job that starts
  a little early still belongs to its slot). A `success`/`fail` closes the
  newest `running` check-in row of the last 24 h if there is one, so a long
  job's result lands on the slot it started on.

## Endpoint

`POST /api/internal/crons/:cron/checkin`, body `{"status": "start" |
"success" | "fail", "duration_ms"?: int, "error"?: short class}`.

- **Capability grant only**, the same one the metrics channel uses: a
  `runtime_heartbeat` grant with `:heartbeat_write`, delivered to the VM as
  `HEARTBEAT_TOKEN` by EnvBuilder today. No env change, so no restart wave.
  The shared `INTERNAL_API_TOKEN` and other grant types get 403.
- **Identity from the grant**: the project is the grant's slug, and the
  cron is looked up in that project only. A cron of another project, or a
  cron that is not `:checkin`, is 404.
- **GDPR**: nothing from the body is stored or logged except `status`,
  `duration_ms` and an `error` that matches a short class pattern
  (`[A-Za-z0-9_.:-]{1,64}`); anything else is dropped.
- Rate limit per grant (120/min), like the metrics channel.
- Route listed in `GrantRouteScope` as `:self_checked`.

## Alert

`CronCheckinLate` (notify, shadow like the other cron rules, runbook
`infrastructure/runbooks/cron-checkin-late.md`):

- the newest slot older than `grace_s` (and not older than the cron itself)
  has no `succeeded` check-in; or
- the newest check-in reported `fail`.

Paused crons never alert. The phase 1 rules (`CronFailed`, `CronMissed`,
`CronOverrun`, `CronNoReplica`) skip check-in crons, so one problem raises
one alert.

## Surface

- `set_cron` takes `kind` (`http` default, `checkin`) and `grace_s`;
  `run_cron_now` refuses a check-in cron. `list_crons`/`cron_runs` show it.
- The edge deny map skips check-in crons (no path).
- docs/crons.md: a check-in section with a curl/fetch snippet.
- opscenter-runtime (separate PR): check-in helpers for PHP, Python and the
  Node package, reading `HEARTBEAT_ENDPOINT`/`HEARTBEAT_TOKEN`.

## Tests (first, red on main)

Auth (no grant, the shared bearer, another type, another project's cron),
slot assignment and DST, idempotent pings, long-job closing, late detection
and grace, reported fail, paused, no body in rows or logs, the tick never
enqueues a check-in cron, phase 1 rules skip it, the edge map skips it.
