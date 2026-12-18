# build_agent pipeline down (cluster membership + claim recency)

**Symptom:** Alert `build_agent pipeline liveness: …`. The message names which
signal(s) tripped:

- `absent from the fusebox cluster (no build_agent… node connected)` — no
  fusebox node sees a `build_agent…@…` peer.
- `N build(s) :queued and unclaimed (oldest <age>s, >300s)` — work is piling up
  that nothing is claiming.

The build VM can look perfectly healthy on `/drift` while this fires:
`Fusebox.HeartbeatPump` derives `ReplicaState.health` from VM *presence* (a
`firecracker --id <name>` process), not app liveness. build_agent has no public
`/health`, so its real liveness is *"in the fusebox cluster and claiming
builds?"* — which is exactly what this rule checks (B-082).

This is the 2026-06-03 failure mode: build_agent's BEAM died and came back
**mis-identified** (wrong node name/cookie from a contaminated env, B-081), so it
was not in the cluster and claimed nothing, yet `health` stayed `:ok`. The
pipeline was silently down ~40 min.

## Likely Causes

1. **build_agent BEAM dead.** The VM is up but the app crashed and did not
   respawn (heart misconfigured, or a boot that never started the daemon).
2. **Wrong identity (B-081).** build_agent booted with a contaminated env —
   wrong `RELEASE_COOKIE` or `RELEASE_NODE` — so `Node.connect/1` to fusebox
   fails (cookie mismatch) and it never joins the cluster. Cluster signal
   catches this even though a BEAM is running.
3. **Claim path broken.** build_agent is connected but `QueuePoller` is wedged
   or every build crashes immediately — the queue signal fires while the
   cluster signal stays green.
4. **build_agent's own self-deploy.** A swap of the build_agent project briefly
   drops it from the cluster. The rule widens the queue window during a deploy
   (`defer_when {:project_deploy, 2.0}`); a single-tick cluster blip during a
   deploy is expected and self-resolves.

## Diagnostic Commands

```bash
# Is build_agent in the fusebox cluster? (run on a host)
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "fusebox-ctl rpc 'Node.list()'"            # expect a build_agent…@… node
# or from a remote_console on the fusebox node: Node.list()

# Is the queue moving backwards?
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 6432 -U ops_center -d ops_center -x -c \
    \"SELECT id, status, source_ref, claimed_by, claimed_at, inserted_at \
      FROM build_queue WHERE status IN ('queued','building') ORDER BY inserted_at;\""

# Is the build VM process actually present (kernel truth)?
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 "fusebox-ctl list"
```

## Remediation

1. **Wrong identity / dead BEAM (causes 1–2):** push the env and restart the
   build VM. The env push is mandatory — build_agent has no source of truth for
   its cookie/node name other than the pushed env (see
   [[project-build-agent-start]]). `init-extra.sh` inside the VM restarts the
   app from the persistent sidecar. Confirm it rejoins: `Node.list()` on a
   fusebox node shows `build_agent…@…`.
2. **Catastrophic VM/rootfs corruption:** rebuild from Ansible —
   `ansible-playbook playbooks/rebuild-build-vm.yml` (runbook
   `build-agent-rebuild.md`). Splits state across the immutable
   `build-container.ext4` rootfs and the mutable `build_agent_cache.ext4`
   sidecar.
3. **Claim path broken (cause 3):** check build_agent logs in VictoriaLogs for
   `QueuePoller` errors or crash-looping builds; if a single poisoned
   `:queued`/`:building` row blocks progress, `StaleBuildReaper` fails stuck
   `:building` rows automatically, and a poisoned `:queued` row can be cancelled
   via the build pipeline view.
4. **Self-deploy window (cause 4):** no action — confirm the alert clears within
   a tick or two after the swap completes.

## Notes

- Backlog: [B-082](../../docs/backlog/B-082-build-agent-pipeline-liveness-alert.md).
- Rule: `OpsCenter.Monitoring.Rules.BuildAgentDown`. Cross-project
  (`MonitoringTick`, 1-min cadence). Ships in shadow (dashboard-only) until
  2026-06-10, then routes `:notify`. Promotion to `:page` is the follow-up once
  a shadow week confirms no self-deploy flap.
- Extends the B-072 lesson ("`health=:ok` means the VM exists, not that the app
  is serving") to the build path. Pairs with B-008 (`build_queue` terminal
  without artifact) and B-081 (env-identity assertion). Manifest §1.6.
```
