# Project cron jobs: scheduled, monitored, stack-agnostic

Status: **design for review.** Nothing here is implemented.

## The problem

Tenant apps need scheduled work: clean-ups, reminders, reports, Laravel's
scheduler. Today each app brings its own:

- a Laravel app runs `schedule:work` in every VM (the reference shim) and
  relies on `onOneServer()` with a Redis lock;
- a Next.js app exposes `/api/cron/*` routes protected by a bearer secret,
  and something outside has to call them (on its old host, the server's
  crontab);
- a Flask app would need APScheduler or a crontab.

OpsCenter sees none of it. The only signal is `LogAnalysis.Rules.CronNotRun`,
which pattern-matches error lines that mention "cron". A job that silently
stops running produces no log line, so it is never noticed. And when every VM
of a project is down, nothing runs and nothing says so.

Requirements from the owner:

1. Crons are visible and monitored in OpsCenter: what exists, when it last
   ran, how long it took, whether it failed, when it runs next.
2. A cron runs even when a VM (or a host) is down.
3. It works the same for PHP, Node and Python apps.

## What exists and can be reused

| Piece | Where | Reuse |
|---|---|---|
| Leader-elected scheduler | Oban 2.24 with `Oban.Peers.Global` and `Oban.Plugins.Cron` (`config/config.exs`). Platform crons already run leader-only, on whichever control-plane node leads. | Run project crons from the same Oban: a per-minute leader tick, like `MonitoringTick`. Survives the loss of one control-plane host. |
| Cron expressions | `Oban.Cron.Expression` (in OSS Oban) parses and matches cron expressions. `Oban.Plugins.Cron` only takes a static crontab; dynamic crontabs are an Oban Pro feature. | Parse and evaluate per-project specs in our own tick. |
| Time zones | No time zone database is a dependency today (no `tz`/`tzdata`). | Add one, so a spec can say `Europe/…` and DST is handled. |
| Reaching a project's VMs | `Jobs.HealthChecker` probes each replica directly at `http://<observed_ip>:<port><health_path>`, filtered by `Placements.http_serving?/3` and heartbeat freshness. `<slug>.internal` also resolves to running VMs (unbound, B-5119). | Pick a healthy, serving replica the same way, and fail over to the next. |
| Command execution in a VM | Host agent `Fusebox.VM.exec/3` (SSH with the exec key) is used today only for pinned commands (the search-index quiesce, `meili_quiesce_build/1`). No generic exec RPC exists, by design. | A narrow `run_cron_command` RPC that only runs commands the artifact declares. |
| Guest → control plane auth | Capability grants for `/api/internal/metrics` and `/analytics` (B-3252/B-3261): identity comes from the grant, never the payload. | Same pattern for cron check-ins. |
| App runtime libs | Elixir `ops_center_runtime`, PHP `ops-center/runtime`, Python `opscenter-runtime` (heartbeat, metrics, log shipping). None for Node. | Thin check-in helpers per lib. |
| Alerts and runbooks | Monitoring rules with runbook links; situations and notifications (Slack/Discord). | New rules: missed run, failed run, overrun, missed check-in. |
| Logs | VictoriaLogs, with project and source fields. | Ship each run's outcome and output as `source:cron`. |

## Options

### A. Control plane triggers an HTTP route

A per-project cron spec names a path. The leader's per-minute tick finds due
crons, enqueues one Oban job per (cron, scheduled slot), and the job sends
`POST http://<healthy replica>:<port><path>` with a per-project bearer
secret. On a connection failure or 502/503 it tries the next healthy replica.
It records the status code and duration; no response body (B-21 review, GDPR).

- Runs when a VM or a host is down: any serving replica on any host takes it,
  and the scheduler itself moves with Oban leadership.
- Stack-agnostic with **zero app code** when the app already has routes (the
  Next.js case). A Laravel or Flask app adds one route per job, or one route
  that runs its scheduler.
- Limits: the HTTP request must finish within a timeout (long jobs should
  enqueue work and return 202). Jobs that are commands, not routes, do not fit.

### B. Control plane runs a command in one VM

Same scheduler, but the job asks the host agent of a host running a healthy
replica to execute a command in that VM (`php artisan schedule:run`,
`flask cleanup`, `node dist/jobs/x.js`). Exit code, duration and output are
recorded.

- Fits commands, and gives Laravel the classic model for free: one
  `php artisan schedule:run` per minute, on exactly one VM, decided centrally.
  `schedule:work` and the `onOneServer()` lock are no longer needed.
- Security: exec into tenant VMs is a strong capability. It must stay narrow:
  only commands declared in the artifact (see D), argv without a shell, as
  the app's run user, with a timeout. The control plane never sends free-form
  commands.
- Needs a host-agent release and an RPC with tests; more work than A.

### C. Apps schedule themselves, OpsCenter only watches (check-ins)

Laravel `schedule:work`, BullMQ repeatable jobs, APScheduler keep running in
the apps. Each run pings OpsCenter: `start`, `ok` or `fail` (dead-man's
switch, like healthchecks.io). OpsCenter knows each job's expected schedule
and alerts when a check-in is late or a run fails.

- Least change for apps that already schedule themselves; also covers jobs
  inside long-running workers.
- **Does not meet requirement 2.** When all VMs are down nothing runs;
  OpsCenter can only report the miss. Exactly-once depends on each app's
  locking (Redis lock, BullMQ's repeat keys).
- Needs a check-in helper per stack; Node has no runtime lib.

### D. Hybrid: one declared spec, executed by A/B, watched by C

Each cron is declared once, with a `kind`:

```yaml
# .opscenter/cron.yml in the repository (shipped in the artifact)
timezone: Europe/Rome
jobs:
  - name: cleanup-pending-reservations
    schedule: "*/10 * * * *"
    http: { path: /api/cron/cleanup-pending-reservations, method: POST }
    timeout: 60s
  - name: scheduler
    schedule: "* * * * *"
    command: [php, artisan, schedule:run]   # kind B
    timeout: 300s
  - name: nightly-export
    schedule: "0 3 * * *"
    checkin: true                           # kind C: the app runs it, OpsCenter watches
    grace: 30m
```

- The repository is the source, so a cron change ships, reviews and rolls back
  with the code. The builder copies the file into the artifact; applying a
  version syncs the project's cron rows. Changes appear on `/drift` before
  they take effect (visibility before action).
- An operator can pause or run a cron now from the UI or MCP without a
  deploy; that override is recorded.
- Until the repository file exists, crons can be declared over MCP/UI.

## Behaviour, whichever executor

- **Exactly-once vs at-least-once.** One Oban job per (cron, scheduled slot),
  enforced by Oban's unique option on those keys: a slot is enqueued at most
  once even across a leader change. Execution is at-least-once only if the
  cron is marked `retry: true` (the job must be idempotent); default is no
  retry, the failure is recorded and alerted.
- **Overlap.** Default `overlap: skip`: a slot whose previous run still
  executes is recorded as `skipped_overlap`. `allow` is opt-in.
- **Time zones.** Each spec has a time zone (project default, then UTC).
  Slots are computed in that zone; DST gaps and repeats follow the usual cron
  rule (a 02:30 job runs once on both DST days). Needs a tz database dep.
- **Catch-up after an outage.** A per-cron toggle, set over MCP/UI:
  `catch_up: none` (default, missed slots are recorded as `skipped_missed`)
  or `latest`: when the scheduler was down, run only the most recent missed
  slot, if it is younger than `catch_up_window`. Never a burst of every
  missed slot.
- **Trigger secret (A).** A generated per-project secret, bound to the app as
  an env var (`OPSCENTER_CRON_TOKEN`, bundle or env file), sent as
  `Authorization: Bearer`. A project that already has its own secret can
  name that binding and header instead, so it needs no code change. Calls go
  to VM addresses directly, never through the public edge. **The public edge
  refuses the declared paths of every kind A cron by default** (HAProxy
  rules generated from the cron rows, visible on `/drift`); a per-cron
  `public: true` opts out.
- **Timeouts.** Per cron, bounded (HTTP default 60 s, command default 300 s,
  max 1 h); an overrun is recorded and alerted.
- **Logs.** Each run writes one structured line to VictoriaLogs
  (`source:cron`, project, cron, slot, replica, status, duration) plus the
  bounded body or output. Run rows keep metadata only, so logs stay the one
  place for content (and its retention).
- **Surface.**
  - UI: a Crons tab per project (schedule, next run, last run, status,
    duration sparkline, pause, run now) and a fleet view of failing crons.
  - MCP: `list_crons`, `cron_runs`, `run_cron_now`, `pause_cron`,
    `resume_cron`, plus `set_cron`/`delete_cron` until the repository file
    is the source.
- **Alerts** (each with a runbook):
  - `CronFailed` (N consecutive failures, default 1 for daily, 3 for
    frequent);
  - `CronMissed` (a due slot never started: scheduler or no healthy replica);
  - `CronOverrun`;
  - `CronCheckinLate` (kind C);
  - `CronNoReplica` (A/B found no serving replica). This is the one that
    answers "all VMs down".
  - `CronNotRun` (the log rule) stays for apps outside this model.

## Adoption per stack

| Stack | Kind A (HTTP) | Kind B (command) | Kind C (check-in) |
|---|---|---|---|
| Next.js / Node | Existing routes, zero code if the bearer secret is mapped | `node dist/…` scripts, once B exists | A small `fetch` helper (no Node runtime lib yet) |
| Laravel | A route per job, or one route running `Artisan::call('schedule:run')` | `php artisan schedule:run` every minute: no code at all | PHP runtime: `->onSuccess()/->onFailure()` hooks pinging OpsCenter |
| Flask | A route per job | `flask <command>` | Python runtime helper |

## Recommendation

**D, built in this order: A first, then check-ins (C), then commands (B).**

A meets all three requirements with the least new capability: it reuses the
leader-elected Oban, the healthy-replica selection the health checker already
does, and an HTTP call. Check-ins come second because they cover apps that
keep their own schedulers and give an honest "missed" signal. Command
execution comes last, because exec into tenant VMs needs the most care, but
it is what makes Laravel's scheduler central with no code.

### Phases

| Phase | Content | Size |
|---|---|---|
| 1 | `Cron` and `CronRun` resources; tz dependency; leader tick + unique per-slot jobs; HTTP executor with replica failover and secret binding; overlap, timeout, catch-up; VictoriaLogs lines; MCP tools; alerts `CronFailed`, `CronMissed`, `CronOverrun`, `CronNoReplica` with runbooks; project Crons tab | 4–5 days |
| 2 | Check-in endpoint on capability grants; `CronCheckinLate`; helpers in the PHP and Python runtimes and a documented `fetch` snippet for Node | 2 days |
| 3 | `.opscenter/cron.yml`: builder ships it, version apply syncs rows, drift shows the diff | 2 days |
| 4 | Host-agent `run_cron_command` for declared commands only (argv, run user, timeout, output cap), the control-plane executor, and the Laravel reference shim switched from `schedule:work` to a kind B `schedule:run` | 3 days |

### Migration examples

- **Next.js app with three `/api/cron/*` routes and an existing bearer
  secret:** declare three kind A crons with that binding as the secret.
  No app change. Its old host's crontab is switched off at cut-over, not
  before (both running would double-run reminders).
- **Laravel app on `schedule:work`:** phase 1–2: keep `schedule:work` and add
  check-ins for jobs that matter. Phase 4: one kind B cron
  `php artisan schedule:run`, remove `schedule:work` from the shim; jobs with
  `onOneServer()` keep working (the lock is simply uncontested).

## Decisions (owner, 2026-12-23)

1. **Source of truth:** MCP/UI first. `set_cron`/`delete_cron` and the Crons
   tab ship in phase 1; the repository file stays phase 3.
2. **Missed runs:** a per-cron config toggle (`catch_up: none | latest`),
   default `none`.
3. **Edge:** cron paths are blocked from the public internet by default.
4. **Commands in the VM (phase 4) are required**, not optional: Laravel and
   other command-shaped jobs depend on it.
5. **Retention:** `CronRun` rows kept 30 days; content lives in logs.
