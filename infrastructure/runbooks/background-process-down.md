# Background Process Down or Flapping

**Rules:** `OpsCenter.Monitoring.Rules.BackgroundProcessDown`, `OpsCenter.Monitoring.Rules.BackgroundProcessFlapping` (B-46)

**Symptom:**

- **Down:** on a serving replica, a declared background process (a queue worker, Horizon, a websocket server) runs fewer instances than declared for 2 minutes. Or its state can't be read. Or the state hasn't been refreshed for 5 minutes.
- **Flapping:** the guest supervisor marked an instance flapping. That means 5 failed runs within 10 minutes. A failed run is a non-zero exit, or a run shorter than `start_seconds`.

## Background

Each project VM runs `procsup`, a small supervisor that the host agent installs into `/run/ops`. It starts each declared `argv` `processes` times and restarts it with a backoff. It discards the process's output (OpsCenter never collects it) and stops the processes gracefully before the VM goes away: `stop_signal`, then `stop_seconds`, then SIGKILL.

A clean exit after `start_seconds` (for example Laravel's `--max-time` / `--max-jobs`) is a normal restart, not a failure.

Once a minute, the control-plane leader does two things through the host agent:

- installs each serving replica's spec;
- reads each supervisor's state into `BackgroundProcessState`.

A `replicas: one` process runs on exactly one replica. It moves to another server only when its old server proves it stopped there, or proves the VM is gone. If the old host doesn't answer, the process stays assigned there and this alert fires: one runner, or none, never two.

**Likely Causes**

- The command fails: a bug, a missing dependency, a wrong `argv`, or an env var the process needs and doesn't have.
- `start_seconds` is longer than the process normally lives. Every run then counts as failed.
- `error: host_lacks_process_support`: the host agent is older than the core. The upgrade runs core and host in lockstep; finish the host side.
- `supervisor down` on a fresh VM: the next sync (within a minute) installs it. If it stays down, check that the VM accepts the host agent's SSH.
- `supervisor unreachable` with a `badrpc` error: the host agent is down or partitioned from the control plane.
- `state not refreshed`: the sync job doesn't run. Check the Oban leader and the `BackgroundProcesses.Sync` errors in the control plane's logs.

**Diagnostic Commands**

```
# MCP
list_processes(project: "<slug>")      # per server: running/declared, supervisor, restarts, failed, last exit, error
get_logs(project: "<slug>")            # the app's own log (OpsCenter keeps no process output)
list_vms()                             # which replicas serve
```

**Remediation**

1. Fix the cause in the app (a deploy) or the declaration (`set_process` with the corrected `argv`, `start_seconds`, `run_user` or `working_dir`).
2. Restart after a config change outside the declaration: `restart_process`. Not needed after a deploy, because new VMs start fresh.
3. To stop the noise while you fix it: `pause_process`. Remember `resume_process`.
4. Host agent too old or unreachable: follow the host agent's upgrade or incident runbook. Don't start processes by hand in a guest; the next sync would undo it.

**Escalation**

A queue that isn't processed delays the app's mail, notifications and payments. If a fix isn't quick, tell the project owner what is waiting.
