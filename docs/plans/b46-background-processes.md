# B-46: declared background processes

## Problem

Long-running app processes (queue workers, Horizon, websocket servers, any
stack's workers) are started today by the app's shim in restart loops in
every replica (`shim-examples/laravel.sh`, `keep_running`). Fusebox
supervises only `/run/app.pid`, so OpsCenter cannot see whether a worker
runs, how often it restarts, or whether it crash-loops. A worker that must run
once has no single-runner guarantee beyond application-level locks. On a VM
stop the shim's own stop order decides whether a job is cut off mid-way.

## Model

A project declares background processes (`OpsCenter.Domain.BackgroundProcess`),
modelled on Laravel Forge's background-process form:

| Field | Meaning | Default / bounds |
|---|---|---|
| `name` | identifier, `^[a-z0-9][a-z0-9_-]{0,39}$`, unique per project | required |
| `argv` | the command as a list of strings, never a shell string | required, 1..64 items |
| `run_user` | user to run as; `nil` = the app's user (`APP_RUN_USER`, else as the app runs today) | `nil`; `root` refused |
| `working_dir` | absolute path | `/opt/app` |
| `processes` | instances per replica | 1, 1..16 |
| `replicas` | `all` (every replica) or `one` (exactly one replica fleet-wide) | `all` |
| `start_seconds` | minimum runtime for a start to count as successful | 1, 0..300 |
| `stop_seconds` | grace after `stop_signal` before SIGKILL | 30, 1..3600 |
| `stop_signal` | `TERM`, `INT`, `QUIT`, `HUP`, `USR1`, `USR2` | `TERM` |
| `paused` | declared but not run | false |

A Laravel queue-worker builder (the Forge "Queue worker" tab) is offered as an
input form on `set_process`: `queue_worker: %{connection, queue, backoff,
sleep, rest, timeout, tries, memory, force, max_time, max_jobs}` builds
`argv = ["php", "artisan", "queue:work", connection, "--queue=…", …]`. If the
job `timeout` is not below `stop_seconds`, `set_process` warns: `queue:work`
finishes the current job on SIGTERM, so a shorter grace kills jobs mid-way.

`replicas: one` adds `assigned_server` (managed by the control plane, never
set by hand).

## Mechanism: a host-owned supervisor in the guest

Options considered:

- **Shim restart loops (today).** Invisible, per-app, no graceful order.
- **A supervisor baked into the guest base image or the language runtimes.**
  Needs an image rebuild or four runtime releases, and stays stack-specific.
- **The host agent driving every process over SSH.** One SSH round-trip per
  restart decision; a host restart kills supervision.
- **Chosen: `procsup`, a small POSIX-sh supervisor the host pushes into the
  VM.** The host agent writes `/run/ops/procsup` (from its own `priv/`), one
  launcher per process (`/run/ops/procs.d/<name>.cmd`) and its settings
  (`<name>.conf`), then starts `procsup` detached, or sends it SIGHUP to reload.
  It runs inside the guest, so supervision survives host-agent restarts; it
  needs nothing but `/bin/sh` (busybox), so every stack image works unchanged;
  and it is versioned with the host agent.

Safety of the rendered files: the host validates every field again (it does
not trust core), renders each argv item single-quoted with `'` escaped, and
writes integers and enum tokens only into `.conf`. No declared value reaches a
shell unquoted. A launcher sources `/etc/app.env` (as the shim does), `cd`s to
`working_dir` and `exec`s the argv; `run_user` goes through `su-exec`, falling
back to busybox `su` (same as Fusebox's `run_as`).

Secrets bound as `bundle` reach a process the same way they reach a shim
command: the argv starts with the runtime's exec wrapper (for Laravel
`vendor/bin/opscenter-runtime-exec php artisan horizon`), which fetches the
bundle with the boot token. The docs show this.

### Supervision rules (`procsup`)

- Each instance runs in its own loop. A run counts as **failed** when it exits
  non-zero, or exits at all within `start_seconds`. A clean exit (status 0)
  after `start_seconds`, which is what `queue:work --max-time/--max-jobs`
  does, is a normal restart and never counts as a failure.
- **Flapping:** 5 failed runs within 600 s. The instance keeps restarting with
  a backoff that doubles from 5 s up to 60 s, and its state says
  `flapping=1` until it runs longer than `start_seconds` again.
- Output: stdout and stderr go to `/dev/null`. Apps log through their logger
  (`LOG_CHANNEL=opscenter` and the runtimes' syslog), so no process output is
  stored or shipped by the platform (GDPR: workers may print records).
- State per instance in `/run/ops/procs/<name>.<i>.state` (key=value): pid,
  started_at, restarts, failed, last_exit, last_exit_at, flapping.
- `procsup stop <name>` / `procsup stop-all`: send `stop_signal`, wait up to
  `stop_seconds`, then SIGKILL; loops stop restarting first.

### Reporting

Changed while building: core PULLS the state in the same pass that delivers
specs, instead of a host-side pump posting to a new internal endpoint. One
path (the reconciler's existing RPC), no new internal-API surface or token
scope, and an older host agent answers `undef`, which core records as
`host_lacks_process_support`. `BackgroundProcesses.Sync` calls
`Fusebox.ControlPlane.process_state(slug, vm_name)` (one SSH `cat` per VM)
and keeps the latest row per (project, server, process) in
`BackgroundProcessState`: desired and running instances, restarts, failed,
last exit, flapping, spec hash, reported_at, degraded_since, error.

### Delivery and reconciliation

Core owns the desired state; `BackgroundProcesses.Sync` (Oban, every minute,
leader only, and right after any `set/delete/restart`) computes the spec for
each (project, server) with a serving replica and calls
`Fusebox.ControlPlane.apply_processes(slug, spec)` over the existing RPC
path when the reported spec hash differs, or the supervisor is not running
(a fresh VM, or a version swap). A swap starts the new VM without processes;
the next sync gives them to it.

### `replicas: one`: at most one runner

- The control plane picks `assigned_server`: the first serving server in
  `target_servers` order.
- It moves only when the assigned server has no serving replica, AND that
  server's host agent confirmed the process stopped (it applied a spec without
  it and reported 0 running), OR it reports the project's VM gone. If the old
  host is unreachable, the process stays assigned there and alerts: at most
  one runner is preferred to availability (a partitioned host may still run
  it).
- On one host, a version swap has two VMs of the project. `apply_processes`
  first removes `one` processes from every sibling VM of the project on that
  host and waits for them to stop, before it starts them in the target VM.

### Graceful stop

`Fusebox.VM.stop_app/2` (before every VM destroy, swap or recycle) runs
`procsup stop-all` first, bounded by the largest `stop_seconds` + 5 s, then
the shim's `stop`. So workers get their signal and grace before the app and
the VM go away. With immutable VM swaps, `queue:restart` and
`horizon:terminate` in a deploy script are unnecessary.

## Alerts

- `BackgroundProcessDown`: for 2 minutes a replica that should run a
  non-paused process reports fewer running instances than declared, or its
  supervisor has not reported (state older than 2 minutes). Includes
  `replicas: one` stuck on an unreachable host.
- `BackgroundProcessFlapping`: any instance reports `flapping=1`.
- Runbook: `docs/runbooks/background-process-down.md` (covers both).

## Operator surface

- MCP (admin only; every write is an audited OperatorAction): `set_process`,
  `delete_process`, `list_processes`, `restart_process` (restart bumps a
  generation in the spec; `procsup` restarts that process's instances
  gracefully). `set_process` also pauses and resumes (`paused`).
- Mission page tab **PROCESSES**: per process its declaration, per replica
  running/declared, restarts, last exit, flapping; admins get Restart, Pause and
  Resume.

## Migration from the shim loops

The Laravel reference shim drops its `keep_running` loops for Horizon and the
scheduler:

- The scheduler becomes one kind B cron, `php artisan schedule:run` (B-44).
- Horizon and queue workers become declared processes.

The heartbeat and metrics loops stay in the shim. They are runtime plumbing,
not app work. Projects that keep their loops keep working; declaring the
same worker twice would run it twice, so the upgrade note says: remove the
loop, then declare.

## Upgrade

Lockstep: core and host agent both at the release before declaring processes
(an older host has no `apply_processes`; core records the RPC failure and the
sync shows it on `/drift` instead of failing silently).

## Tests (test-first)

Core:
- validation and refusals (argv shape, name, root, bounds, signal);
- queue-worker builder and the timeout warning;
- admin-only and audited;
- spec per server (`all`/`one`, paused);
- single-runner move rules (no move without confirmed stop; unreachable host
  keeps the assignment);
- state ingest auth (shared token accepted only from the host pipeline as for
  heartbeats; a VM grant refused);
- alerts;
- the tab.

Host:
- rendering (quoting of hostile argv, refusals of root and bad names);
- `procsup` behaviour in a real `/bin/sh`: clean exit after `start_seconds` is
  not a failure, an early exit is, flapping after 5, backoff, stop ordering
  and SIGKILL after `stop_seconds`, no output written;
- sibling stop before start for `one`;
- `stop_app` runs `stop-all` first.
