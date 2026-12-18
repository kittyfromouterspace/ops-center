# 00 — Principles

These are the load-bearing ideas. Every other file in this playbook is a consequence of one of them.

Source of truth: `docs/manifest.md` §1. This file restates each principle, says what it rules out, and points to the contract it lives in.

---

## 1. Declarative desired state

A deploy is a database row, not a procedure. The webhook records *what should be running*; nothing else.

**Rules out:**
- "Run this Ansible playbook to deploy."
- "SSH in and start the new VM."
- Mix tasks or scripts that mutate runtime infra outside the reconciler.

**Lives in:**
- `OpsCenter.Domain.ProjectIntent.desired_version` (the artifact hash)
- `OpsCenter.Domain.ProjectIntent.desired_source_ref` (the git sha)
- `OpsCenter.Domain.ProjectIntent.desired_config_hash` (env + secret surface)

**One-shot allowance:** `mix opscenter.build_agent.bootstrap` exists *because* the build pipeline is also a project and needs an out-of-band path to come up from zero. See manifest §5.3 amendment.

---

## 2. Reconciliation, not orchestration

Convergence happens via two parallel loops (`Reconciler.Loop` GenServer + `ReconcilerShadowRun` Oban) reading desired vs observed state and invoking idempotent primitives until they agree. No long-lived state machines, no per-deploy coordinators.

**Rules out:**
- Async fire-and-forget workflows in the control path.
- "Rollback transactions" — a failure means the next tick re-evaluates.
- Coordinators that hold state in memory across ticks.

**Mechanical primitives must be idempotent and synchronous.** Calling `start_vm_for_version(slug, hash, config_hash, opts)` twice with identical arguments produces an identical result. See manifest §3.4.

**Lives in:**
- `OpsCenter.ControlPlane.Reconciler.{evaluate, Loop, Decision}`
- `Fusebox.ControlPlane.{start_vm_for_version, health_check_vm, stop_vm_for_version, apply_config, register_artifact, distribute_artifact}`

---

## 3. Content-addressed artifacts

Every build produces a `<sha256>.ext4` at a canonical path. Hashes are immutable. Mutable refs are banned.

**Rules out:**
- `-current.ext4` symlinks (legacy; removed 2026-05-21).
- "latest" tags, mutable `Project.current_version` reads.
- Distribution by re-build. Same hash on a different server is achieved via `distribute_artifact`, not a second `mix release`.

**Carve-out:** the build_agent VM's persistent build cache (`/build/_build`, `/build/.hex`, `/build/.mix`, `/root/.asdf`). Lives on a sidecar ext4 volume declared in Ansible. Reproducible from public package registries — a cache, not a source of truth. See manifest §1.3 carve-out + §2.2.

**Lives in:**
- `/var/lib/firecracker/artifacts/<slug>/<hash>.ext4`
- `OpsCenter.Domain.BuildArtifact` rows with `:ready` / `:failed` / `:gc_eligible` statuses

---

## 4. Self-reported observed state

Reality reports itself. Fusebox reads `/proc/*/cmdline` for running VMs. In-VM apps POST `health` + `cluster_peers` via `OpsCenter.Runtime.HeartbeatSender`. OpsCenter never infers.

**Rules out:**
- "Check the registry / cache to see what's running." Use kernel truth.
- Two writers for the same column. Field-by-field ownership documented in the resource definition.
- Local fallbacks that diverge from a remote source.

**Sharpening (post-2026-05-03):** "self-reported" means **kernel reality**, not subsystem caches. `Fusebox.KernelTruth` reads `/proc/*/cmdline`; `VMRegistry` is metadata enrichment only. See manifest §1.4 + §5.1 #11.

**Lives in:**
- `OpsCenter.Domain.ReplicaState` (Fusebox writes `observed_version`/`observed_config_hash`; in-VM writes `health`/`cluster_peers`)
- `Fusebox.HeartbeatPump` (host → OpsCenter)
- `OpsCenter.Runtime.HeartbeatSender` (VM → OpsCenter, started transitively)

---

## 5. Self-healing infrastructure

A reboot recreates everything. Where state is in memory only (VM processes, in-flight builds), the reconciler restores it from desired state on the next tick.

**Rules out:**
- "Run this command after every reboot."
- Manual systemd-networkd / nftables edits.
- Workarounds that bypass automation. The fix is in code, not in muscle memory.

**Reboot-safe by construction.** Every infrastructure resource has an Ansible role; every operational fact has a runbook.

**Lives in:**
- `infrastructure/roles/*` (declarative)
- `infrastructure/playbooks/*.yml` (composition)
- `infrastructure/runbooks/*.md` (operator procedures)
- `Fusebox.Autostart` (re-adopts VMs from `recovery.json` on fusebox restart)

---

## 6. Visibility before action

Every divergence between desired and observed state must be visible on `/drift` within one reconciler tick. Banners, status pills, and decision rows exist so a human can override or pause.

**Rules out:**
- "Silent self-correcting" features without an off-switch.
- Background reconciliation invisible to the operator.
- "Eventual consistency that can mask drift" — see manifest §5.3.

**Lives in:**
- `OpsCenterWeb.DriftLive` (`/drift`)
- `OpsCenter.Domain.ReconcilerDecision` (audit row)
- `ProjectIntent.paused` (operator escape)

---

## 7. Operator override is first-class

Pause, rollback by setting `desired_version` to a previous hash, and `/drift` per-row primitive dispatch (manifest §5.1 #15) are the system working as designed.

**Rules out:**
- Designs where "the only fix is to redeploy."
- Coupling operator escape hatches to the reconciler's health (the 2026-05-03 cascade taught us this — when the loop is sick, the escape hatch must still work).
- Audit gaps: every operator action persists with timestamp, user, and reason.

**Lives in:**
- `ProjectIntent.paused`
- `ProjectIntent.desired_version` (settable to any hash with a `BuildArtifact` row)
- (Future) `OperatorAction` audit rows from `/drift` button dispatch

---

## Tension between the principles

These principles can pull against each other. When they do, **principle 7 wins** — a system that cannot be operated by a human in extremis is more dangerous than one with manual recovery paths.

| Tension | Resolution |
|---|---|
| Declarative state (1) vs operator override (7) | Operator override writes facts (`desired_version`, `paused`). The reconciler still drives convergence. |
| Idempotent primitives (2) vs self-healing (5) | Idempotency is *how* self-healing works. If a primitive is not idempotent, it cannot be retried safely. |
| Content-addressed artifacts (3) vs build cache reality (5) | The carve-out is explicit: build cache is a *cache*, not a source of truth. Clearing it costs time, not correctness. |
| Self-reported state (4) vs visibility (6) | `/drift` shows the latest heartbeat AND the time since. If a replica stops reporting, the *absence* is the signal. |

When in doubt, write down which principle the change respects and which it stretches. If you can't name one, the change is wrong.
