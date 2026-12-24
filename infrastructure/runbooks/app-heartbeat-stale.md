# Runbook: AppHeartbeatStale

**Alert:** `AppHeartbeatStale` (B-337/B-299) — a kernel-running VM whose app has
stopped heartbeating. `:warning` when some replicas of a project are app-dead (a
peer still serves), `:critical` when **all** are (a real user-facing outage).

## What it means

The Fusebox host pump stamps `health=ok` + a fresh `last_heartbeat_at` for any
*kernel-running* firecracker process — even if the app inside died. So the
control plane reads the replica as `:converged` while it serves nothing. The one
honest signal is the in-VM `app_last_heartbeat_at` (pushed by the app's own
HeartbeatSender); when it goes stale on a version-converged, pump-`ok` replica,
the app is dead. This is the shape that left AppC + other_app silently dead
for 3 days (2026-06-19) and the `example_app_ingest` crash-loop that ran ~13 h
undetected (2026-06-20). It covers every role — HTTP and non-HTTP singletons
alike.

The rule stays quiet while the project has a swap open (or one that ended under
5 minutes ago), because a short stale window during a deploy is normal. That
quiet window lasts only for the first **30 minutes** of a dead app clock (B-2334).
A build that never boots makes the reconciler swap and roll back in a loop, so a
swap is always open: on 2026-10-27 other_app's build crash-looped on
server4 for ~5 h with this rule silent. If it fires while `/drift` shows
swaps cycling, the new build is bad: read its boot log and pause the project
so the peer still on the old build is not swapped too.

## This is usually self-healing — confirm the self-heal, don't race it

The reconciler self-heals this exact condition (B-337): past its recreate
threshold it **stops the dead VM and recreates it with a fresh boot-token**
(peer-protected, one replica at a time, staying on the same pinned version). So
the normal path is: this alert fires → the reconciler recreates → the alert
clears within minutes. If it clears on its own, no action is needed (the alert
was the audit trail).

**Act only when the alert persists** — that means the self-heal is held
(peer-protection: no peer serving and an earlier replica still recovering →
`:await_app_recovery` on `/drift`) or the recreate keeps failing (the new boot
dies the same way).

## Diagnose a persistent one

```sh
# Which replica(s), and how stale:  /drift shows app_last_heartbeat_at per replica.
# Get into the dead VM and read the app's own logs:
fusebox-ctl ssh <vm>
#   look for: secrets bootstrap 401 (B-324/B-339 boot-token), a config-provider
#   crash before `heart`, a NIF on_load failure, OOM, or a migrate that never
#   finished. These are the recurring crash-loop classes.
```

Common root causes + fixes:
- **Secrets-401 boot loop** — `[ops_center_runtime secrets] bundle fetch failed status=401
  {"error":"invalid_token"}` means the VM's token ROW IS GONE (410 `expired` /
  `disabled` would mean the row exists). Since B-339 `BootTokenRefresher` mints and
  pushes a fresh token for such a VM within about a minute and the heart loop's
  next attempt consumes it; the B-337 recreate is the fallback. Until 2026-09-14
  the boot-token pruner deleted every consumed row a day after issue (B-1549), so
  VMs older than a day had none. If it still 401s, see `boot-token-stuck.md`.
- **Heartbeat placement dead with `app_status: "ok"`** — a killed app freezes its
  verdict at its last value. Since B-1546 the reconciler recreates it once its
  clock is stale past 1200s AND its host CPU is idle (< 0.25 cores over 15 min);
  expect the recreate ~20 min after the death. No CPU samples = no recreate.
- **Stale baked env** (wrong role / foreign dist IP) — `fusebox-ctl stop` the VM;
  the reconciler recreates it from the current intent.
- **Crash on a real bug** (NIF, ChromicPDF no-sandbox, OOM) — the recreate won't
  help; roll `desired_version` back to the last good artifact.

## Manual recovery (if the self-heal is wedged)

```sh
fusebox-ctl stop <vm>     # the reconciler then recreates it with a fresh boot-token
```

This is exactly what the B-337 self-heal automates — only needed if the automatic
path is held or disabled.

## See also

- `all-replicas-down.md` — when the VM itself is down (pump stopped, `health != :ok`)
- `boot-token-stuck.md` — secrets bootstrap wedged (B-324/B-339)
- `health-signal-stale.md` — the /health pipeline (feeding /drift + SLI) froze
- B-337 (self-heal) / B-299 (detection) / B-284 (the false-converge guard)

## The app never reported (B-38)

The finding can also name replicas whose app has never sent a heartbeat
("app never reported, host probe reads no_ip" or "http_error"). The
reconciler does not self-heal these, because it has no app clock to judge.
`deployment_status` shows the same replicas with `app_reachable: false`.

- `no_ip`: the VM has no address the host can reach. Check `list_vms` for the
  replica's `observed_ip`, and the VM's boot console (`get_vm_logs`) for its
  network setup. A recycle (`recycle_vm`, with the owner's go) gives it a
  fresh boot.
- `http_error`: the app answers but fails `/health`. Read the app logs
  (`get_logs`) for the error.
