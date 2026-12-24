# B-44: command crons (kind B) run in a VM through the host agent

Phase 4 of [cron-design.md](cron-design.md).

## Goal

A cron can run a declared command in one VM of its project, for example
`php artisan schedule:run` once a minute for the whole fleet, instead of a
scheduler in every replica. OpsCenter decides centrally where and when it
runs; the host agent only runs well-formed declared commands.

## Shape

- **Cron (core).** `kind` gains `:command`; a new `command` attribute holds
  the argv (a list of strings, never a shell string). `path` is required for
  `:http` and absent for `:command`. Command timeout default 300 s, max 1 h.
  `set_cron` takes `kind` and `command` and validates argv: 1 to 32 items,
  each 1 to 1024 bytes, no control characters.
- **Run user.** Not a field. The command runs as the app's own run user,
  exactly like the daemon: the host reuses its `run_as` launch shim, which
  reads `APP_RUN_USER` from the VM's `/etc/app.env`. The control plane can't
  choose a user, so it can't ask for root when the app runs unprivileged.
- **Runner (core).** Same replica selection as HTTP crons
  (`Crons.Targets`). For each target: check the target server's host agent
  is connected; if not, the command never started, so try the next replica.
  Then one RPC call, without the reconnect-and-retry `fusebox_rpc` does:
  - the host refused before starting (validation, VM not on that host, SSH
    could not open a session), or the host agent is too old: try the next
    replica;
  - anything after the command started (lost connection, RPC timeout,
    command timeout, non-zero exit) is final. Running a job twice is worse
    than one recorded failure (the #120 rule).
- **Recorded.** `CronRun` gets `exit_code`. `error` holds a class
  (`exit 3`, `timeout`, `host connection lost`, ...). The command's output
  is discarded in the VM and never stored or logged: an app may print
  personal data (the #120 GDPR reasoning); apps log through their own logger.
- **Host agent.** `Fusebox.ControlPlane.run_cron_command(slug, vm_ip, spec)`:
  validates the spec itself (argv rules, timeout at most 3600 s; it doesn't
  trust the control plane's caps), finds the running VM of that project
  with that address on this host, and runs, as root over the per-VM SSH key:
  `cd /opt/app`, the launch shim, `/etc/app.env` exported, then
  `run_as timeout -s KILL <s> '<argv>'... >/dev/null 2>&1`, each argument
  single-quoted. Returns `{:ok, %{exit_code, timed_out, duration_ms}}`,
  `{:error, {:not_started, reason}}` or `{:error, {:lost, reason}}`.
- **Edge.** Command crons have no path: the cron deny map and `set_cron`'s
  deniability check only consider HTTP crons.

## Docs

`docs/crons.md` kind B section; `docs/profiles.md` and the Laravel reference
shim switch from `schedule:work` in every replica to one kind B
`schedule:run` (no `onOneServer()` needed); `docs/upgrading.md`: upgrade
core and host agent together before declaring a command cron (a host agent
without `run_cron_command` records the run as failed).

## Tests (written first)

Core: validation of kind/command/path; deny map ignores command crons;
runner fails over only when not started, never after; RPC timeout and lost
connection are final with one RPC call; exit codes and timeouts recorded;
no output in run rows or log lines. Host: spec refusals (shell string,
empty argv, control characters, too many args, timeout over the cap),
quoting (no interpolation of `$`, backticks, quotes), VM lookup by project
and address, classification of SSH errors into not started vs lost.
