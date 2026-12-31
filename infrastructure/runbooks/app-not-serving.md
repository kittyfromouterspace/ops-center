# Runbook: AppNotServing

**Alert:** `AppNotServing` (B-87). An HTTP app does not answer the host's probe
although its VM is up and its in-VM heartbeat is fresh or was never sent.
Always `:warning`; it notifies when it has been on the board for 3 minutes.
The message says `1/2` when a peer still serves and `ALL n` when none does.

## What it means

The host agent asks every local VM's app for `/health` on the VM's own port
every 30 s (`Fusebox.AppLivenessProbe`) and reports the answer on the pump
heartbeat. For this replica the answer is one of:

| Reading | Meaning |
| --- | --- |
| `unreachable` | Nothing accepted the connection within 2 s, or it was refused. |
| `http_error` | The app answered `/health` with a 4xx or 5xx. |
| `no_ip` | The host has no address for the VM. |

The VM process runs, so `AllReplicasDown` is quiet. The in-VM heartbeat is
fresh or absent, so `AppHeartbeatStale` is quiet and the reconciler does not
recreate the VM. Typical cases:

- a runtime that sends the heartbeat from its own loop (PHP, Node) while the
  web server or its worker pool has died or hangs;
- a static site that sends no heartbeat and whose web server stopped;
- an app that listens on a port other than the `PORT` in its env.

## Check

1. Which replicas: `deployment_status` shows `app_probe_status` and
   `app_reachable` per server. The edge: `haproxy_backends` shows whether the
   backend still has a server UP.
2. The app's own logs: `get_logs` with `project` and `server`, and
   `get_vm_logs` for the console. Look for the web server exiting, a full
   worker pool, out-of-memory kills.
3. `get_env` for the project: is `PORT` the port the app listens on? Is the
   project's port the same?
4. Recent changes: a deploy, a config change, a host update (`entity_timeline`).

## Fix

- One replica, a peer serves: `recycle_vm` for that replica (through the
  approval it asks for). The edge already sends visitors to the peer.
- All replicas: the cause is most likely in the release or the config. Roll
  back to the previous version or correct the config; a recycle alone will
  bring up the same fault.
- `http_error` on an app that serves its pages: its `/health` is failing
  (a dependency it checks, such as the database). Fix the dependency, not the
  VM.

Do not restart processes on the host by hand; change the intent and let the
reconciler act.

## When it is wrong

- A project whose health path is not `/health` is not judged on `http_error`.
  If it still fires with `unreachable`, the app is not listening on `PORT`.
- A placement without an HTTP listener must have health check strategy
  `heartbeat`; then this rule ignores it.
