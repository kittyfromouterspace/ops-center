# Project crons

The control plane runs project crons (B-21). A cron is a row in ops_center. On each slot, the leader runs it in one healthy replica of the project, either as one HTTP request (kind A) or as a declared command in that VM (kind B), and records the result. Nothing is scheduled inside a VM, so a stopped VM, a swap or a host reboot does not stop a project's crons. It works the same for every stack: the job is an ordinary route in the app (Laravel, Next.js, Phoenix or Python).

Design: [plans/cron-design.md](plans/cron-design.md). This page covers kind A (HTTP, the control plane runs the job), kind B (commands in the VM, see [Commands in the VM](#commands-in-the-vm-kind-b)) and kind C (check-ins, the app runs the job and OpsCenter watches; see [Check-ins](#check-ins-kind-checkin)). Crons are declared over MCP/UI, or in the app's repository file (`.opscenter/cron.yml`, B-43; see [The repository file](#the-repository-file-opscentercronyml)).

## Declaring a cron

A cron is declared in one of two places: over MCP or the UI (`source: manual`), or in the app's `.opscenter/cron.yml` (`source: file`, see [the repository file](#the-repository-file-opscentercronyml)). Over MCP, use `set_cron` (admin only):

```
set_cron(project: "example_app", name: "cleanup-sessions",
         schedule: "*/10 * * * *", timezone: "Europe/Rome",
         method: "post", path: "/api/cron/cleanup-sessions",
         secret_env: "CRON_SECRET")
```

- **`schedule`**: a five-field cron expression, evaluated in `timezone` (IANA; default `Etc/UTC`). It handles DST: a 02:30 job in a zone that skips 02:00–03:00 does not run that night.
- **`secret_env`**: the env-var name of one of the project's own bindings. The runner resolves it server-side and sends `Authorization: Bearer <value>`. With `auth_header: "x-cron-secret"` it sends the raw value in that header instead. **Never pass a secret value to `set_cron`**: create the binding with `set_secret` / `set_binding` first. `set_cron` warns when the binding is missing or inactive, and when a non-public cron has no `secret_env` at all. **Always set `secret_env` on a non-public cron:** the edge rule below is defense in depth only, and the secret is the job's real authentication.
- **`timeout_s`** (default 60, max 3600): how long to wait for the answer.
- **`overlap`**: `skip` (default) skips a slot while the previous run is still in flight. `allow` runs them side by side.
- **`catch_up`**: `none` (default) records slots missed while the scheduler was down as `skipped_missed`. `latest` runs the newest missed slot once, if it is within `catch_up_window_s` (default 3600). There is never a burst.
- **`retry`**: `true` retries a failed or timed-out run up to 3 attempts on the same row. Use it only for idempotent jobs.
- **`public`**: `false` (default) means the public edge refuses the path from outside (see [The public edge](#the-public-edge)). Only the control plane reaches it, over the internal network. Set it to `true` only for a path that must also be public.
- **`alert_on_skip`**: `true` (default) raises an alert when a slot is skipped: `CronMissed` for a `skipped_missed` slot, `CronOverrun` for a `skipped_overlap` one. Set it to `false` for a job where a skipped slot is expected, for example one that often outlasts its interval on purpose. A scheduler that stopped acting on due slots, or a run stuck past its timeout, still alerts.

Optional fields keep their current value when `set_cron` updates a cron. `false` counts as a value: `public: false` turns a public cron back to edge-refused.

## The repository file (`.opscenter/cron.yml`)

An app can declare its crons next to its code. The cron change then ships, is reviewed and rolls back with the code.

```yaml
# .opscenter/cron.yml in example_app's repository
timezone: Europe/Rome            # default for every job; Etc/UTC if absent
jobs:
  - name: cleanup-pending
    schedule: "*/10 * * * *"     # five fields, or @hourly/@daily/@weekly/@monthly/@yearly
    http: { path: /api/cron/cleanup-pending, method: POST }
    timeout: 60s                 # seconds, or "<n>s", "<n>m", "<n>h" (max 1h)
    secret_env: CRON_SECRET      # the project's binding with the trigger secret
  - name: nightly-report
    schedule: "0 3 * * *"
    http: { path: /api/cron/report }
    overlap: allow               # skip (default) | allow
    catch_up: latest             # none (default) | latest
    catch_up_window: 2h          # 60s .. 7d
    retry: true                  # idempotent jobs only
    public: false                # default: the public edge refuses the path
    auth_header: x-cron-token    # default authorization (sends Bearer <secret>)
  - name: scheduler              # kind B (B-55): a command in the VM
    schedule: "* * * * *"
    command: [php, artisan, "schedule:run"]   # an argv list, never a shell string
    timeout: 10m                 # default 5m for a command cron
    alert_on_skip: false         # any kind: a skipped slot raises no alert
  - name: nightly-export         # kind C (B-55): the app runs it and checks in
    schedule: "0 3 * * *"
    checkin: { grace: 30m }      # or checkin: {} for the default 15m
```

- **The kind is the block.** Each job has exactly one of `http`, `command` or `checkin`. An explicit `kind:` is allowed when it agrees. Keys a kind has no use for are refused: `secret_env`, `auth_header` and `public` are only for `http`; `timeout` and `retry` are not for `checkin`. Command items follow the rules in [Commands in the VM](#commands-in-the-vm-kind-b); quote an item YAML would read as a number (`"5"`). Needs a builder and an OpsCenter with B-55: an older OpsCenter refuses the new keys and shows the entry on /drift.

- **The build checks it.** The builder reads the file right after the checkout, before any of the app's own code runs, and validates it strictly: known keys only, cron expressions, names, paths, durations and the kinds this version runs. An invalid file fails the build with the job and the reason, so it never reaches a deploy. `paused` is not allowed in the file: pausing is an operator action.
- **A deploy applies it.** When the project's desired version changes (a new build, a repin or a rollback), OpsCenter makes the project's file-managed crons match that version's file: it creates new entries, updates changed ones (keys left out go back to their defaults) and deletes file-managed crons the file no longer lists. A version without the file has no file-managed crons.
- **Manual crons are never touched.** A file entry with the name of a manual cron is refused, not merged. Rename one, or delete the manual cron so the file can manage it.
- **Refused entries fail closed.** An entry OpsCenter rejects (an unknown time zone, say), or a non-public path the edge could not refuse, is not applied, and an existing row of that name is kept.
- **Operators keep their overrides.** `set_cron` and `delete_cron` refuse a file-managed cron and point at the file. `pause_cron`, `resume_cron` and `run_cron_now` still work, and a pause survives later deploys.
- **/drift shows the difference.** The panel "Crons: repository file vs DB" lists refused entries and every cron where the desired version's file and the rows disagree (for example a sync that has not run yet).

## Running

- `CronTick` runs every minute on the leader. It is an Oban Cron job, so it moves with leadership.
- Each run is an Oban job on the `crons` queue, unique per (cron, slot, trigger). The first thing it does is insert a `CronRun` row with that identity, so a slot runs at most once even across a leader change.
- **Replica choice and failover.** The runner picks replicas the same way the health checker does: a heartbeat in the last 5 minutes, an observed IP, and a passing HTTP check. It moves to the next replica only when the request never reached the app: connection refused, host unreachable, network unreachable, DNS failure, or a 502/503 from the app's proxy. A timeout, a connection reset, a closed connection or any other answer is final, because the app may already have the request and running the job twice is worse than one recorded failure.
- **No replica serving:** the run is `no_replica` and `CronNoReplica` fires.
- **Paused crons** advance silently, and there is no catch-up of the pause. `run_cron_now` still works on them.
- **Logs:** one log line per run, with VictoriaLogs fields `component: cron`, `project`, `cron`, `cron_status`, the HTTP status and the replica. The app's response body is never stored or logged, because an app may echo personal data in it; run rows keep only the status code and the error class.
- **Retention:** run rows are kept for 30 days (`CronRunPruner`, daily).

## Commands in the VM (kind B)

A command cron runs a declared argv in one VM of the project, through that server's host agent (B-44):

```
set_cron(project: "example_app", name: "scheduler", schedule: "* * * * *",
         kind: "command", command: ["php", "artisan", "schedule:run"],
         timeout_s: 120, overlap: "allow")
```

- **`command`**: the argv, a list of 1 to 32 strings of at most 1024 bytes each. It is never a shell string: no pipes, `&&`, variables or globbing. Control characters and single quotes are refused. To run a pipeline, ship a script in the app and declare it.
- **Where and as whom.** In `/opt/app`, with `/etc/app.env` in the environment, as the app's own run user (`APP_RUN_USER`, exactly like the daemon; root only when the app itself runs as root). The control plane can't choose the user. Bundle secrets are not in that environment: a framework runtime that fetches them itself (the PHP and Python runtimes do, at bootstrap) needs nothing else, otherwise wrap the command in the runtime's exec helper.
- **`timeout_s`**: default 300 for a command, max 3600. The guest runs it under `timeout -s KILL`; a killed run is recorded as `timeout`.
- **Output is discarded** in the VM. It is never sent to the control plane, stored or logged, because a command may print personal data. Run rows keep the exit code and an error class (`exit 3`, `timeout`, `interrupted`). Log from the job through the app's logger.
- **Failover.** The same replica choice as HTTP crons. The runner moves to the next replica only when the command did not start: the host agent is not connected, is too old to know command crons, or refused (no such VM on that host, or SSH could not open a session). Once the command started, a lost connection, an RPC timeout, a non-zero exit or a timeout is final.
- **Deploys.** A deploy replaces the VM. Before the host stops a VM, it sends SIGTERM to every cron command running in it (its whole process group) and waits up to 30 s (`cron_drain_grace_ms` in the host agent's config) for it to end. That run is recorded as `interrupted`: not a success, never retried, and never run again on the new VM for that slot. The next slot runs on the new code.
- **The host checks too.** The host agent validates the argv and the timeout again, single-quotes every argument, and runs only in a VM of that project at the address the control plane chose. It does not trust the control plane's checks.
- **The public edge** is not involved: a command cron has no path.

### Laravel's scheduler as one command cron

One `schedule:run` per minute for the whole project, instead of `schedule:work` in every replica:

- **`timeout_s: 120`**, not 60. With sub-minute tasks (`everySecond()` to `everyThirtySeconds()`), `schedule:run` keeps running until the end of the minute instead of exiting.
- **`overlap: "allow"`.** A sub-minute run ends at :59 while the next slot starts at :00. With `skip`, that slot would be recorded as `skipped_overlap` and raise a false `CronOverrun`. Laravel keeps its own tasks from overlapping (`withoutOverlapping()`). Once per-cron skip alerts can be turned off (`alert_on_skip`), the scheduler cron can also set that.
- **`onOneServer()`** is no longer needed, since only one VM runs the scheduler, but it is harmless. **`withoutOverlapping()`** still needs a shared cache store (`CACHE_STORE=redis`), because consecutive runs can land on different VMs.
- **Maintenance mode:** Laravel skips tasks itself while the app is down (unless a task has `evenInMaintenanceMode()`). The platform does nothing extra.
- **Deploys:** Laravel recommends `schedule:interrupt` after a deploy so a running `schedule:run` does not keep using old code. Here the old VM is stopped and its `schedule:run` gets SIGTERM first (see Deploys above), so no extra step is needed.

## The public edge

A cron path is not served through the public edge unless the cron is `public: true` (owner decision 2026-12-23). The control plane keeps `/etc/haproxy/cron-deny.map` current on every edge over the HAProxy stats socket. Keys are `<host><path>/` for every domain of the project, and values are `cron:<slug>/<name>`. `ft_https` answers 404 when the normalised host+path of a request starts with a key. This works on both edge models (static edge and file model). The runner calls replicas directly, so the rule never blocks it.

- **What counts as the same path.** The request is normalised the way the keys are: percent-decoded, lowercased, port dropped, a trailing `/` added, slashes merged, `/./` removed. So `/api/cron/job`, `/api/cron/job/x`, `//api/cron/job`, `/api/cron/%6Aob` and `/API/CRON/JOB` are refused, while `/api/cron/jobs` is served. The query string never counts: a cron declared as `/api/cron/job?batch=50` is denied as `/api/cron/job`, and the runner still calls it with its query.
- **Not normalised:** `..` segments (for example `/x/../api/cron/job`). The trigger secret stays the job's authentication; the edge rule is defense in depth.
- **Nothing is dropped silently.** `set_cron` refuses a non-public cron whose path can't become a deny key (for example one that decodes to a space). A cron already stored with such a path is logged at error level and listed on /drift as not enforced. If the crons can't be read at all, the deny map is left as it is on the edges instead of being emptied.
- **Visible on /drift:** the "Edge: cron paths refused" panel lists every rule and, for each edge, whether its live map is in sync. "Not enforcing" means the edge did not answer, or its HAProxy has not loaded the map yet.
- **Rollout:** the `haproxy` role seeds the map file and adds the rule (`haproxy_cron_deny: true` by default). Run the role on every edge, one host at a time (`--tags haproxy`, check `--list-tasks` first), then open /drift: the "Edge: cron paths refused" panel must show each edge in sync. Until the role has run, the map file is written but HAProxy does not use it, and /drift shows the edge as not enforcing.
- `set_cron` and `delete_cron` push the map at once. The regular edge-map sync (`HAProxyConfigSync.sync_domain_maps/0`) also keeps it current, for example after a domain change.

## Check-ins (kind `checkin`)

Some jobs stay in the app: an in-app scheduler (for example `schedule:work`), a queue's repeatable job, APScheduler. Declare them as check-in crons. The app runs the job and reports each run; OpsCenter records it and alerts when a run is late or fails. OpsCenter never runs a check-in cron, so unlike kind `http` it cannot keep the job running while every VM is down: it can only report the miss.

```
set_cron(project: "example_app", name: "nightly-export", kind: "checkin",
         schedule: "0 3 * * *", timezone: "Europe/Rome", grace_s: 1800)
```

- **`grace_s`** (default 900, 60 to 86400): how long after a slot a `success` may arrive. Set it above the job's real duration.
- No `path`, no `secret_env`, no edge rule, and no `run_cron_now`: the app owns the job.

The app reports to `POST /api/internal/crons/<name>/checkin` with its runtime grant (`HEARTBEAT_TOKEN`, the same credential as heartbeats and metrics; the shared fleet bearer is refused):

```sh
curl -fsS -X POST "${HEARTBEAT_ENDPOINT%/heartbeat}/crons/nightly-export/checkin" \
  -H "Authorization: Bearer $HEARTBEAT_TOKEN" -H 'Content-Type: application/json' \
  -d '{"status": "success", "duration_ms": 1234}'
```

```js
// Node without the runtime package
await fetch(process.env.HEARTBEAT_ENDPOINT.replace(/\/heartbeat$/, '/crons/nightly-export/checkin'), {
  method: 'POST',
  headers: { Authorization: `Bearer ${process.env.HEARTBEAT_TOKEN}`, 'Content-Type': 'application/json' },
  body: JSON.stringify({ status: 'start' }),
});
```

The runtime packages wrap this: PHP `CronCheckin` (including `hooks($event, $name)` for Laravel's scheduler), Python `checkin` / `with_checkin`, Node `cronCheckin` / `withCronCheckin`.

- **`status`**: `start`, `success` or `fail`. `duration_ms` is optional; without it a `success` after a `start` is timed from the start.
- **`error`**: optional, kept only if it is a short class name such as `PDOException` (`[A-Za-z0-9_.:-]{1,64}`). Nothing else from the body is stored or logged, because an app may echo personal data.
- **Slots**: a ping belongs to the newest slot at or before its arrival plus one minute. One run row per slot, so repeated pings are idempotent. A `success`/`fail` closes the newest open (`running`) check-in of the last 24 hours, so a long job's result lands on the slot it started on.
- **Answers**: `202` recorded; `403` without a runtime grant; `404 unknown_cron` for a name that is not a check-in cron of the grant's own project; `422` for another status; `429` past 120 pings a minute per grant.

## Tools and UI

| Tool | Does |
|---|---|
| `list_crons(project)` | Schedule, next run, last run, flags |
| `cron_runs(project, cron, limit)` | Recent runs: status, HTTP status or exit code, replica, duration, error |
| `set_cron(...)` | Create or update by name |
| `delete_cron(project, cron)` | Delete the cron and its runs |
| `run_cron_now(project, cron)` | Queue one manual run |
| `pause_cron` / `resume_cron` | Pause or resume |

All the write tools are admin only, and each writes an `OperatorAction` row (`cron_set`, `cron_delete`, `cron_pause`, `cron_resume`, `cron_run_now`).

The project page has a **CRONS** tab with the same list. Everyone who can open the project sees each cron and its run history (the last 20 runs: slot, trigger, start, duration, status, HTTP status, replica, attempts, error class). Admins also create, edit and delete crons there (a form with every `set_cron` field) and run, pause and resume them. Every change goes through the same actions as the MCP tools, so it is held to the same admin policy and audited the same way. `set_cron`'s warnings appear above the table; a refusal keeps the form open with the reason.

## Alerts

| Rule | Fires when | Runbook |
|---|---|---|
| `CronFailed` | The newest finished runs are failed or timed out: 1 for hourly-or-slower crons, 3 in a row for more frequent ones | `infrastructure/runbooks/cron-failed.md` |
| `CronMissed` | The scheduler has not acted on a due slot for 5 minutes, or the newest slot was `skipped_missed` | `cron-missed.md` |
| `CronOverrun` | A run is still `running` past its timeout plus 2 minutes, or the newest slot was `skipped_overlap` | `cron-overrun.md` |
| `CronNoReplica` | The newest run found no serving replica | `cron-no-replica.md` |
| `CronCheckinLate` | Check-in crons only: the newest slot older than `grace_s` has no `success`, or the newest check-in reported `fail` | `cron-checkin-late.md` |

The first four skip check-in crons, so one problem raises one alert. All five notify. They are in shadow until 2027-01-07, while the first projects adopt crons. Paused crons never alert. A cron with `alert_on_skip: false` raises neither skipped-slot shape (see above).

## Adopting it

1. Make sure the job is a route that does the work and returns 2xx, and checks the secret.
2. Put the secret in a binding: `set_secret` + `set_binding`, or reuse the app's existing one.
3. `set_cron` for each job, then `run_cron_now` and `cron_runs` to confirm.
4. Remove the old scheduler, such as a host crontab or the platform's own scheduler, only after the first scheduled runs succeed. Otherwise both run the job.

For a job the app keeps scheduling itself: declare a check-in cron with the app's own schedule, wire the runtime helper (or the snippet above) around the job, deploy, and check `cron_runs` after the first slot.
