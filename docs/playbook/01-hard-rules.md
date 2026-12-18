# 01 — Hard Rules

Non-negotiable. Each rule has a reason rooted in production scar tissue. Breaking one of these is a regression even if the immediate change "works."

If a rule is in your way, **amend the manifest first** — do not work around the rule. PRs that violate one of these without a manifest amendment must be rejected.

---

## R1. No manual deploys

> "All code via pipeline; only Ansible for config."

**The only ways code enters production:**
1. Push to GitHub → webhook → build → reconciler converges.
2. `mix opscenter.build_agent.bootstrap <git_sha>` — out-of-band cross-compile path for build_agent only (manifest §2.2). Currently deferred (see §5.1 #21).

**Forbidden:**
- `scp` of a tarball to a server.
- `git pull && mix release` on a host.
- Running an artifact-build script that bypasses `BuildAgent.QueuePoller`.

**Reason:** Every "just this once" manual deploy hides config drift. The 2026-05-03 cascade started with a manually deployed ops_center missing a fusebox cookie env var.

---

## R2. No firefighting

> "Fix automation, not symptoms."

**Examples of firefighting (refused):**
- `sed` on `/etc/firecracker/<slug>.env` to add a missing key.
- `iptables -I FORWARD -j ACCEPT` to "unblock" a service.
- Manually deleting a tap and restarting fusebox-vm-*.
- `systemctl reload haproxy` after editing `/etc/haproxy/services.d/` by hand.

**Required response when something is broken:**
1. Identify which automation produced the broken state (or failed to).
2. Reproduce the failure with an Ansible playbook or a code path.
3. Fix the automation. Push. Let convergence take it.

**Allowed exceptions:**
- Reading from prod: `ssh`, `journalctl`, `fusebox-ctl list`, `curl http://localhost:PORT/health` from inside a VM, `psql` SELECTs.
- Operator escape via `ProjectIntent.paused = true` or `desired_version` rollback (manifest §5.3).
- `fusebox-ctl eval "Fusebox.Env.write(...)"` to re-render an env file the EnvBuilder produces — because the fusebox is the actuator for that file, not a third party.

---

## R3. Update Ansible AND runbooks for every infra change

Any change that touches a host (new service, sysctl, port, file, systemd unit, network) requires:

1. **Ansible role updated.** The change is reproducible by `ansible-playbook` on a fresh host.
2. **Runbook updated.** `infrastructure/runbooks/<topic>.md` reflects the new operational surface.
3. **Playbook composition.** `site.yml` / `harden.yml` / `rebuild-server.yml` include the new role if needed.
4. **CLAUDE.md updated** if the change is visible to future agents (new convention, new directory, new env var).

If a change is documented only in a commit message, it doesn't exist.

---

## R4. Never symlink persistent VM rootfs

> "Loop-mount on the host is forbidden while the VM owns the file."

**Reason:** the build_agent rootfs was corrupted on 2026-05-22 by a host-side chroot loop-mount of an ext4 image Firecracker was using. Kernel does not share cache between two mounts of the same backing file. Mutating one side silently corrupts the other.

**Required pattern for persistent state:**
- Rootfs: immutable, rebuilt by Podman (never loop-mounted on the host).
- Persistent state: sidecar ext4 volume mounted *only inside the VM* as `/dev/vdb`.

If you need to inspect a VM's rootfs from the host, **stop the VM first**. If you need to inspect a sidecar, **stop the VM first**. Never both at once.

The build_agent rewrite (`build-container.ext4` + `build_agent_cache.ext4`) is the reference pattern. See `infrastructure/runbooks/build-agent-rebuild.md`.

---

## R5. Screenshots are always production

Any screenshot the user pastes is from production unless explicitly stated. Treat URLs, ports, and IP addresses as live. Do not assume staging.

---

## R6. Idempotency or it doesn't ship

Every primitive the reconciler can call MUST satisfy: calling it twice with identical arguments produces an identical observable result.

**Required for:**
- Every public function in `Fusebox.ControlPlane`.
- Every after-action change in Ash resources.
- Every Ansible role.
- Every operator-facing CLI command.

If a primitive is non-idempotent ("creates a new resource each call"), wrap it in an upsert (lookup-by-natural-key, return existing on conflict) before it ships.

---

## R7. Hosts are not pets

Both bare-metal servers (203.0.113.11 / 203.0.113.12) must be functionally interchangeable. A change applied only to server1 is a bug.

**Practical implications:**
- Every Ansible role runs on `hosts: servers` unless there's a documented per-host carve-out (e.g., build_agent only on server1).
- DNS round-robins both servers. A VM missing on either side = 50% 5xx.
- HAProxy backends include both servers' replicas, not just the local one.

The mgmt VXLAN (`br-mgmt`) was retired 2026-05-19. Cross-host coordination uses **WireGuard (`wg0`)** + fc-bridge subnets routed via WG. Never assume LAN connectivity beyond that.

---

## R8. No mutable refs

> "Everything is content-addressed."

**Forbidden:**
- `-current.ext4`, `-latest.tar.gz`, "blessed" symlinks.
- `Project.current_version` reads — the attribute and column were removed 2026-05-24 (B-002).
- "Newest" lookups by mtime.

**Required:** read `ProjectIntent.desired_version` (the immutable artifact hash). If a VM is running, its name is `<slug>-<12 hex of hash>`. Identity = hash.

---

## R9. One writer per column

> "Field-by-field ownership documented in the resource definition."

Examples:
- `ReplicaState.observed_version` — `Fusebox.HeartbeatPump` only.
- `ReplicaState.cluster_peers` — `OpsCenter.Runtime.HeartbeatSender` only.
- `SwapAttempt.*` — `Reconciler.SwapBook` only (B-104: the writer is the shared bookkeeping module, not the call site — both `Reconciler.Loop` and `ReconcilerShadowRun`'s authoritative dispatch go through it).
- `ProjectIntent.desired_source_ref` — GitHub webhook handler only.
- `ProjectIntent.desired_version` — `PromoteIntentOnReadyArtifact` only.

If a new feature needs to write a column, document the writer in the attribute's `description:` and audit every other call site.

The `ReplicaState` heartbeat-fields / swap-control-fields split shipped as the `swap_attempts` append-only table (manifest §5.1 #12, B-012).

---

## R10. No half-success

A subsystem either succeeds atomically and reports success, or fails leaving state unchanged.

**Forbidden:**
- "VM started but health check pending" as a persistent state. Use `:swap_health_check_new` phase, not a half-written record.
- A primitive that partially mutates state on error.
- "Best-effort cleanup" that leaves orphans.

**Required:** every primitive returns `:ok | {:error, reason}`. On `:ok`, observable state has fully advanced. On `{:error, _}`, observable state is unchanged or precisely-undone.

---

## R11. Pre-commit hooks are not optional

Pre-commit runs: compiler, formatter, `mix_audit`, `sobelow`, `deps_unlock`, `mix test`, runbook linter, telemetry contract check.

**Forbidden:**
- `--no-verify` on commits, except by explicit human request with reason recorded.
- `--no-gpg-sign` to skip signing.
- Skipping individual hooks via env vars.

If a hook fails, fix the underlying issue. Hooks fail because the code is wrong, not because the hook is.

---

## R12. Secrets never appear in logs, commit messages, or memory

- Encrypted at rest (Cloak AES-256-GCM in `OpsCenter.Domain.Secret`).
- `EnvBuilder` decrypts only when assembling the env file; never logs the plaintext.
- `ConfigHash` *fingerprints* secrets (sha256 of values) — never includes plaintext.
- Memory files in `~/.claude/.../memory/` MUST NOT contain credentials, tokens, or passwords.

If a secret leaks into a log line, that's an incident — rotate, redact, document.

---

## R13. Every alert has a runbook

If an alert can page a human, there must be a runbook explaining what to do. Enforced at boot by `OpsCenter.Monitoring.Registry.validate!`. Pre-commit `mix opscenter.lint_runbooks` is mandatory.

No exceptions. See [05-monitoring.md](05-monitoring.md) for runbook structure.

---

## R14. Confirm before destructive or shared-state actions

The agent runs in an environment with prod SSH access. Before any action that is:
- Destructive (delete files, drop tables, `rm -rf`, `ip link del`)
- Hard to reverse (force-push, dependency removal, schema migration)
- Externally visible (push to GitHub, send Slack, PR comments)

…stop and confirm with the operator, even if the same operator authorized a similar action earlier in the session. Authorization is scoped to the specific action.

Exception: actions covered by a standing instruction in `CLAUDE.md` or the user's memory (e.g., "prod SSH for read/debug commands is permitted").

---

## R15. Audit trail for every reconciler decision

Every `ReconcilerDecision` row persists with timestamp, project, server, decision atom, and reason. Every actuator outcome appends to it. Operators can reconstruct any past convergence path.

If a code path mutates infra without writing a `ReconcilerDecision` (or equivalent typed audit row), it's a bug.

---

## R16. Treat the manifest as the contract

`docs/manifest.md` is normative. Code that contradicts it is a bug — in the code, or in the manifest. Pick which one to fix consciously, in writing.

When a change you're about to make doesn't fit, the right next step is:
1. Stop the code change.
2. Write the manifest amendment.
3. Get alignment.
4. Then write the code.

A PR that ships code violating the manifest without amending it must not merge.

---

## R17. Leave the scheduler a seat for the heart

> "CPU-bound bursts must never saturate every vCPU — the BEAM `heart` needs one."

In-VM compute bursts (parse, index, anything driven by a native/NIF hot loop) MUST be bounded so they cannot occupy every scheduler thread. Effective parallelism on a VM with `V` vCPUs must stay **strictly below `V`** — reserve at least one scheduler for the BEAM, or the periodic `heart` beat starves, `heart` concludes the daemon is dead, and re-execs it: a false-positive crash-loop on a VM that was merely busy.

**Forbidden:**
- `Task.async_stream(..., max_concurrency: System.schedulers_online())` for a CPU-bound / NIF stage on a small VM — that pins every scheduler.
- Stacking two unbounded concurrent stages (e.g. an Oban `:ingestion` queue limit × an inner parse fan-out) whose product can exceed vCPU count.
- Long-running Rust/Polars NIF calls with no concurrency cap, on the assumption "the BEAM will preempt" — it can't preempt inside a NIF.

**Required:**
- Cap CPU-bound parallelism via a single tunable held below vCPU count. `ExampleApp.Ingestion.ParseConcurrency` is the reference: it bounds `Task.async_stream` parse stages and documents that *effective* parallelism is `ingestion_limit × parse_concurrency`, which must stay near (under) the vCPU count.
- Prefer **separating the burst tenant from the steady-state tenant onto different VMs** with different resource policies (the `ExampleApp.Role` `:ingest` vs `:web` split) over tuning one VM for both regimes. Burst and steady-state want opposite resource policies; don't make one VM serve both.
- For HTTP-less burst VMs, the heartbeat health gate (manifest §3.4 B-126) is the liveness signal — which makes a starved-heart crash-loop doubly damaging, since the gate can't distinguish "restarting" from "dead."

**Reason:** 2026-06-16 — a example_app ingest VM (4 vCPU) ran the USPTO Polars-NIF parse at full `schedulers_online()` concurrency. The NIF hot loop held every scheduler, the `heart` beat missed its window, `heart` re-execed the daemon, and the VM entered a ~hours-long crash-loop while reporting "merely busy." This is the same physics browser-use.com hit pinning vCPUs during a launch burst (17% session loss → 0% after backing off): **a compute burst starves a shared resource the steady state never stresses.** The fix is structural headroom, not a bigger timeout.
