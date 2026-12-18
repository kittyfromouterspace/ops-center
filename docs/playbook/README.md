# OpsCenter Playbook — Hard Contracts for Agents

**Audience:** any agent (or human) about to make a change to this repository or its production infrastructure.

**Authority order, highest first:**

1. `docs/manifest.md` — the system contract. If anything here conflicts with the manifest, the manifest wins; fix this doc or amend the manifest.
2. This playbook (`docs/playbook/*.md`) — hard rules that turn the manifest into concrete behaviour.
3. `infrastructure/runbooks/*.md` — operator procedures for specific situations.
4. Everything else in `docs/` — design notes, incident write-ups, historical context.

If you only read one file before starting work, read [`01-hard-rules.md`](01-hard-rules.md). The other files exist so you can defend your choices.

---

## The five core principles (manifest §1, restated)

1. **Declarative desired state.** Webhooks, builds, and operator actions write *facts*. The reconciler is the only thing that mutates running infrastructure.
2. **Reconciliation, not orchestration.** Convergence is two parallel loops calling idempotent primitives until reality matches intent. There is no long-lived state machine.
3. **Content-addressed artifacts.** Every artifact is `<sha256>.ext4`. No `-current` symlinks, no "latest" tags. The one carve-out is the build_agent build cache.
4. **Self-reported observed state.** Reality reports itself. Fusebox reads the kernel; in-VM agents report app health. OpsCenter never *infers* what is running.
5. **Self-healing infrastructure.** Reboot-safe by construction. Ansible-managed. Manual recovery procedures are operator escape hatches, not the normal path.

Two more, drawn from incident history:

6. **Visibility before action.** Anything an operator might override must appear on `/drift` before automation touches it.
7. **Operator override is first-class.** Pause, rollback, and the `/drift` per-row primitive dispatch (manifest §5.1 #15) are the system working as designed, not bugs.

---

## File map

| File | What it contracts |
|---|---|
| [00-principles.md](00-principles.md) | The seven principles in full; what each one rules out |
| [01-hard-rules.md](01-hard-rules.md) | Non-negotiable rules for any change to this repo or prod |
| [02-security.md](02-security.md) | Security baseline: secrets, SSH, firewall, network surface |
| [03-self-healing.md](03-self-healing.md) | Patterns that make a change self-healing; anti-patterns to refuse |
| [04-network.md](04-network.md) | Network architecture contracts (WireGuard, fc-bridge, nftables, per-project VXLAN retirement) |
| [05-monitoring.md](05-monitoring.md) | Alert-driven monitoring contracts: SLIs, SLOs, paging vs notify, runbook coupling |
| [06-extending-infrastructure.md](06-extending-infrastructure.md) | How to add new infrastructure (role, playbook, runbook) |
| [07-adding-projects.md](07-adding-projects.md) | How to onboard a new project — full procedure (replaces the older onboarding docs, which have been removed; their incident write-ups live in [`docs/incidents/`](../incidents/README.md)) |
| [09-log-analysis.md](09-log-analysis.md) | Log analysis diagnostic layer: adding rules, finding lifecycle, agent-actionable output |

---

## How agents should use this

Before making any change, ask three questions:

1. **Which principle does this respect?** If the change is in conflict with one, stop and amend the manifest first.
2. **What is the source of truth?** If you're about to "fix" production manually, the fix is wrong — the source of truth is wrong. Update Ansible / the resource / the deployer.
3. **What's the recovery path if I get this wrong?** If the answer is "SSH and patch reality," design the change differently.

When you finish a change, two checks must pass before declaring done:

- **Reboot-safe.** A clean reboot of either bare-metal host recreates everything. If the answer is "run this command," it isn't done.
- **Visible.** The new fact / decision / outcome appears on `/drift` or in a typed audit row. Hidden state is technical debt.

---

## What this playbook is NOT

- It is not a tutorial. Agents are expected to read source code.
- It is not a record of past incidents. Those live in `docs/*-2026-*.md` and the manifest's "post-DATE" callouts.
- It is not a design proposal. New designs amend the manifest, not this directory.

The playbook is a fence. Stay inside it, ship faster.
