# B-21 phase 1: project crons run by the control plane over HTTP

Design: `docs/plans/cron-design.md` (PR #100), owner decisions of 2026-12-23
recorded there. This plan covers phase 1 only. Commands run inside VMs are
phase 4, and the repository file is phase 3.

## Slices (one PR each, each green on its own)

1. **Core** (`feat/b21-cron-core`)
   - `Cron` and `CronRun` resources plus a migration.
   - `tz` as the time zone database.
   - `Jobs.CronTick`: per minute, leader-inserted. It finds due slots per cron and enqueues `Jobs.CronRunner`, unique per (cron, slot).
   - The runner:
     - picks fresh, HTTP-serving replicas the way `HealthChecker` does and fails over to the next one only when the request never reached the app (connect error, 502, 503);
     - resolves the bearer from the project's own binding, server-side, and never logs it;
     - applies the timeout and overlap skip.
   - Missed slots: `catch_up` `none` (default) records `skipped_missed`; `latest` runs the newest missed slot if it is younger than `catch_up_window_s`. Never a burst.
   - Exactly once per slot: a run row with identity (cron, slot, trigger), plus Oban uniqueness.
   - `Jobs.CronRunPruner`: deletes runs older than 30 days.
   - One log line per run with `component: "cron"`, `project` and `cron` fields in VictoriaLogs.
2. **Surface** (`feat/b21-cron-surface`)
   - MCP tools: `list_crons`, `cron_runs`, `set_cron`, `delete_cron`, `run_cron_now`, `pause_cron`, `resume_cron`. Admin-gated like `set_config_key`, with typed audit rows.
   - Alert rules `CronFailed`, `CronMissed`, `CronOverrun`, `CronNoReplica`, each with a runbook.
   - A Crons section on the project page.
3. **Edge** (`feat/b21-cron-edge`)
   - The public edge denies the paths of HTTP crons unless `public: true`.
   - The rule set is visible on `/drift`, with tests for the rendered rules.

## Decisions taken here

- The runner fails over only when the request never reached the app. A timeout or a 5xx other than 502/503 may have run the job, so it is not retried on another replica (no double execution). `retry: true` re-runs through Oban (3 attempts) and needs an idempotent job.
- A cron's bearer is a reference to one of the project's own bindings (`secret_env`, e.g. `CRON_SECRET`), sent as `Authorization: Bearer …` or raw in a custom header. A project's crons can only use that project's secrets.
- The cron's timezone defaults to `Etc/UTC`; a project time zone does not exist yet.

## Tests (first)

- Scheduler (pure):
  - due slot;
  - first sight after creation;
  - missed slot with `none` and with `latest`, inside and outside the window;
  - time zone and DST;
  - paused crons.
- Tick (DB): enqueues one job per due cron and records `skipped_missed`.
- Runner (DB + `Req.Test`):
  - success;
  - fail over on connection refused and 503;
  - no fail over on a timeout or 500;
  - no replica;
  - secret missing;
  - overlap skip;
  - exactly once for a repeated slot;
  - the bearer never appears in the run row or the log.
- Pruner: 30 days.
