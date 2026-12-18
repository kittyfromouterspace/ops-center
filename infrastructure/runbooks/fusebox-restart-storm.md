# Fusebox restart storm

**Symptom:** Alert `fusebox restarted N× in 10m on <server> (>2) — restart storm;
control plane is flapping`. fusebox is restarting in a loop on a bare-metal host.

This is the 2026-06-06 class (B-097): a fusebox **self-deploy** that can't verify
its own restart under host load gets re-issued by the reconciler every tick, so one
deploy becomes `systemd-run … restart fusebox` over and over (~13 restarts in 10
min). Each restart blanks ops-center's RPC view of fusebox and any VM mid-deploy
(→ "fusebox down" / "build-agent down" downstream noise), and the CPU starvation can
tip the Patroni 2-node Raft into a self-demote → transient read-only DB → ops-center
500s (B-098). **The restart storm is the upstream fault; HAProxyDown / BuildAgentDown
/ the DB blip are downstream.**

## Triage — identify the looping driver

```bash
ssh -p 22 root@<server_ip>

# 1. Confirm the storm and its rate
journalctl -u fusebox.service --since '15 min ago' --no-pager | grep -c 'Started fusebox'
journalctl -u fusebox.service --since '15 min ago' --no-pager | tail -50

# 2. Look for the SIGKILL-on-stop signature (loaded host can't stop in time)
journalctl -u fusebox.service --since '15 min ago' | grep -i "timeout\|killed\|Failed with result"

# 3. Is the host saturated? (the amplifier)
uptime            # 1m loadavg vs nproc
nproc
```

Two drivers, distinguished by what's churning:

- **fusebox self-deploy can't verify under load.** Repeating `systemd-run …
  restart fusebox` + `Autostart: Recovered N VM(s)` lines. The self-deploy primary
  is restarted fire-and-forget and the post-restart verify times out under load, so
  the reconciler re-deploys. (Structural fix: B-097 single-flight + self-verify;
  B-099 deploy-load gate.)
- **An interrupted VM cold start feeds the load.** A sidecar/recreate-swap VM (e.g.
  build_agent) whose ~2–3 min cold start (rootfs copy + env-inject + BEAM) is cut
  short by the next fusebox restart, never adopted by `Autostart`, and restarts its
  heavy cold-start churn — keeping the host loaded so the self-deploy verify keeps
  failing. Mutual amplification.

## Mitigation that worked (2026-06-06)

**Shed the load by pausing the churning project so fusebox can converge.** Pause is
on the *intent*, not `projects.status` — the reconciler gates on `ProjectIntent.paused`
(see memory `project-reconciler-pause-and-leader-writes`):

```elixir
# From an ops_center node (writes must hit the Patroni LEADER):
intent = OpsCenter.Domain.ProjectIntent |> Ash.get!(project_id: <id>, authorize?: false)
Ash.update!(intent, %{paused: true}, action: :pause, authorize?: false)
```

On 2026-06-06 pausing `build_agent` dropped its cold-start churn → host load fell →
the fusebox self-deploy finally verified → the loop stopped → the last in-flight
build-agent boot completed. **Unpause once converged** (version + config match →
reconciler `:converged`, a clean no-op).

If fusebox itself is wedged mid-shutdown (SIGKILL loop), let it settle after the
pause; do not manually `systemctl restart fusebox` into a still-loaded host — that
is the exact action the storm is made of.

## Why the alert (don't silence it)

Before B-101 this incident was invisible until users hit 500s. The restart storm is
the earliest, most diagnostic signal — `severity` escalates to `:critical` at ≥5
restarts in the window so a genuine loop is distinct from a noisy double-deploy.
`:unknown` (fusebox unreachable/mid-restart) deliberately stays quiet here so it does
not double-page with `FuseboxPeerUnreachable`.

## Related

- **B-097** — the loop itself (single-flight self-restart, self-verify, Autostart
  finishes interrupted cold starts, env-inject race, `TimeoutStopSec`).
- **B-099** — pre-restart load gate (don't self-deploy into a saturated host).
- **B-100** — control-plane systemd slice isolation (tenant load can't starve fusebox).
- **B-098** — Patroni 2-node Raft self-demote under load (the downstream DB blip).
- Sibling rules: `HaproxyRogueInstance` (B-070), `BuildAgentDown` (B-082).
