# Background processes

A project declares its long-running processes in OpsCenter (B-46): queue workers, Laravel Horizon, a websocket server (Reverb), or any stack's worker. Inside each VM, a small supervisor runs and restarts them. Before the VM goes away, it stops them gracefully. OpsCenter shows their state per server and raises an alert when one is down or flapping.

The model follows Laravel Forge's background processes. Design: [plans/b46-background-processes.md](plans/b46-background-processes.md).

## Declaring a process

MCP or the UI is the source of truth. Use `set_process` (admin only):

```
set_process(project: "example_app", name: "horizon",
            argv: ["vendor/bin/opscenter-runtime-exec", "php", "artisan", "horizon"],
            stop_seconds: 90)
```

| Field | Default | Meaning |
|---|---|---|
| `name` | required | Unique in the project: lowercase letters, digits, `-`, `_`; up to 40 characters. |
| `argv` | required | The command as a **list**. No shell runs it, so `;`, `$()`, pipes and redirects are plain characters. To use a shell, say so: `["sh", "-c", "..."]`. |
| `run_user` | the app's user | The user to run as. `root` is refused. |
| `working_dir` | `/opt/app` | An absolute path. |
| `processes` | 1 | Instances per replica (1–16). |
| `replicas` | `all` | `all`: on every serving replica. `one`: on exactly one replica, fleet-wide (see below). |
| `start_seconds` | 1 | A run shorter than this counts as a failed start (0–300). |
| `stop_seconds` | 30 | Grace after `stop_signal` before SIGKILL (1–3600). |
| `stop_signal` | `TERM` | `TERM`, `INT`, `QUIT`, `HUP`, `USR1` or `USR2`. |
| `paused` | false | Stopped everywhere until resumed. |

When `set_process` updates a process, every field you leave out keeps its current value.

### Laravel queue workers

`queue_worker` builds the `argv` from Forge's queue-worker fields instead:

```
set_process(project: "example_app", name: "queue-default", processes: 2, stop_seconds: 90,
            queue_worker: {"connection": "redis", "queue": "high,default", "timeout": 60,
                           "tries": 3, "max_time": 3600,
                           "wrapper": "vendor/bin/opscenter-runtime-exec"})
```

This becomes `vendor/bin/opscenter-runtime-exec php artisan queue:work redis --queue=high,default --timeout=60 --tries=3 --max-time=3600`.

The fields are `connection`, `queue`, `backoff`, `sleep`, `rest`, `timeout`, `tries`, `memory`, `max_time`, `max_jobs`, `force` and `wrapper`.

Laravel's rules still apply:

- On SIGTERM, `queue:work` finishes its current job. Set `stop_seconds` above the longest job's `timeout`; `set_process` warns when it isn't.
- Keep each job's `timeout` below the connection's `retry_after`.
- `--max-time` and `--max-jobs` make a worker exit cleanly. The supervisor restarts it at once and doesn't count the exit as a failure, as long as the run lasted `start_seconds`.
- `queue:restart` and `horizon:terminate` aren't needed on deploy: a new version starts in new VMs, and the old VMs stop their workers gracefully.

### Secrets

Processes read `/etc/app.env` at start. Secrets bound as `bundle` reach a process only through the runtime's exec wrapper, so put it first in `argv` (`vendor/bin/opscenter-runtime-exec`, as above).

When the project's config changes, its processes restart.

## `replicas: one`

A `one` process runs on exactly one serving replica. The control plane picks the first serving server in the project's `target_servers`.

It moves to another server only after the old one proves the process stopped. Either the old host's agent stopped it and reports no instance, or it reports the project's VM gone. If the old host doesn't answer, the process stays assigned there, and the down alert says so. At most one runner is preferred over availability.

Use `one` for a worker that must not run twice, such as a single consumer of an ordered stream. The Laravel scheduler is better declared as one command cron (`php artisan schedule:run` every minute, see [crons.md](crons.md)): the control plane runs each minute in exactly one VM.

## Running

- Each VM runs `procsup`, a POSIX sh supervisor in `/run/ops`, installed by the host agent.
- Process output goes to `/dev/null`: OpsCenter never collects or stores it. The app's own logs (`LOG_CHANNEL=opscenter`) are where processes write.
- A failed run is a non-zero exit, or a run shorter than `start_seconds`. Failed runs restart with a backoff of 5 s, doubling up to 60 s. Five failures within ten minutes mark the instance **flapping**. A clean run longer than `start_seconds` clears the flag and the backoff.
- On every VM stop (swap, recycle, destroy), the host first runs `procsup stop-all`. Each instance gets its `stop_signal`, then up to `stop_seconds`, then SIGKILL. Only after that does the app's own `stop` run.
- Every minute, the control-plane leader runs `BackgroundProcesses.Sync`. It reads each serving replica's supervisor state, records it, and installs the spec when it changed or the supervisor isn't running (for example, a fresh VM after a deploy). Every change through MCP or the UI also queues a sync at once.

## Watching

- `list_processes(project:)`: per server, running/declared, supervisor state, restarts, failures, flapping, last exit code, and the last error.
- The project page's **PROCESSES** tab shows the same. Admins get Restart, Pause and Resume.
- `restart_process` restarts gracefully on every replica. `pause_process` / `resume_process` stop and start a process. `delete_process` removes it. All four are audited (`OperatorAction`).
- Alerts (runbook `infrastructure/runbooks/background-process-down.md`):
  - `background_process_down`: fewer instances than declared for 2 minutes, an unreadable state, or a state not refreshed for 5 minutes.
  - `background_process_flapping`: an instance is flapping.
