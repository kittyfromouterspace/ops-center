# Project crons

The control plane runs project crons (B-21). A cron is a row in ops_center. On each slot, the leader sends one HTTP request to one healthy replica of the project and records the result. Nothing is scheduled inside a VM, so a stopped VM, a swap or a host reboot does not stop a project's crons. It works the same for every stack: the job is an ordinary route in the app (Laravel, Next.js, Phoenix or Python).

Design: [plans/cron-design.md](plans/cron-design.md). This page covers kind A (HTTP), declared over MCP/UI or in the app's repository file (`.opscenter/cron.yml`, B-43). Check-ins (kind C) and commands in the VM (kind B) come in later phases.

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

Optional fields keep their current value when `set_cron` updates a cron.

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
```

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

## The public edge

A cron path is not served through the public edge unless the cron is `public: true` (owner decision 2026-12-23). The control plane keeps `/etc/haproxy/cron-deny.map` current on every edge over the HAProxy stats socket. Keys are `<host><path>/` for every domain of the project, and values are `cron:<slug>/<name>`. `ft_https` answers 404 when the normalised host+path of a request starts with a key. This works on both edge models (static edge and file model). The runner calls replicas directly, so the rule never blocks it.

- **What counts as the same path.** The request is normalised the way the keys are: percent-decoded, lowercased, port dropped, a trailing `/` added, slashes merged, `/./` removed. So `/api/cron/job`, `/api/cron/job/x`, `//api/cron/job`, `/api/cron/%6Aob` and `/API/CRON/JOB` are refused, while `/api/cron/jobs` is served. The query string never counts: a cron declared as `/api/cron/job?batch=50` is denied as `/api/cron/job`, and the runner still calls it with its query.
- **Not normalised:** `..` segments (for example `/x/../api/cron/job`). The trigger secret stays the job's authentication; the edge rule is defense in depth.
- **Nothing is dropped silently.** `set_cron` refuses a non-public cron whose path can't become a deny key (for example one that decodes to a space). A cron already stored with such a path is logged at error level and listed on /drift as not enforced. If the crons can't be read at all, the deny map is left as it is on the edges instead of being emptied.
- **Visible on /drift:** the "Edge: cron paths refused" panel lists every rule and, for each edge, whether its live map is in sync. "Not enforcing" means the edge did not answer, or its HAProxy has not loaded the map yet.
- **Rollout:** the `haproxy` role seeds the map file and adds the rule (`haproxy_cron_deny: true` by default). Run the role on every edge, one host at a time (`--tags haproxy`, check `--list-tasks` first), then open /drift: the "Edge: cron paths refused" panel must show each edge in sync. Until the role has run, the map file is written but HAProxy does not use it, and /drift shows the edge as not enforcing.
- `set_cron` and `delete_cron` push the map at once. The regular edge-map sync (`HAProxyConfigSync.sync_domain_maps/0`) also keeps it current, for example after a domain change.

## Tools and UI

| Tool | Does |
|---|---|
| `list_crons(project)` | Schedule, next run, last run, flags |
| `cron_runs(project, cron, limit)` | Recent runs: status, HTTP status, replica, duration, error |
| `set_cron(...)` | Create or update by name |
| `delete_cron(project, cron)` | Delete the cron and its runs |
| `run_cron_now(project, cron)` | Queue one manual run |
| `pause_cron` / `resume_cron` | Pause or resume |

All the write tools are admin only, and each writes an `OperatorAction` row (`cron_set`, `cron_delete`, `cron_pause`, `cron_resume`, `cron_run_now`). The project page has a **CRONS** tab with the same list. Admins also get Run now, Pause and Resume buttons there, and they go through the same actions.

## Alerts

| Rule | Fires when | Runbook |
|---|---|---|
| `CronFailed` | The newest finished runs are failed or timed out: 1 for hourly-or-slower crons, 3 in a row for more frequent ones | `infrastructure/runbooks/cron-failed.md` |
| `CronMissed` | The scheduler has not acted on a due slot for 5 minutes, or the newest slot was `skipped_missed` | `cron-missed.md` |
| `CronOverrun` | A run is still `running` past its timeout plus 2 minutes, or the newest slot was `skipped_overlap` | `cron-overrun.md` |
| `CronNoReplica` | The newest run found no serving replica | `cron-no-replica.md` |

All four notify. They are in shadow until 2027-01-07, while the first projects adopt crons. Paused crons never alert.

## Adopting it

1. Make sure the job is a route that does the work and returns 2xx, and checks the secret.
2. Put the secret in a binding: `set_secret` + `set_binding`, or reuse the app's existing one.
3. `set_cron` for each job, then `run_cron_now` and `cron_runs` to confirm.
4. Remove the old scheduler, such as a host crontab or the platform's own scheduler, only after the first scheduled runs succeed. Otherwise both run the job.
