# 03 — Self-Healing Patterns

Self-healing isn't a feature; it's a *property*. Either every component recovers on its own, or the system as a whole doesn't.

A component is self-healing if:

1. Its desired state is in a database row, not in process memory.
2. Failures leave observable signals (rows, telemetry, drift entries) that drive the next attempt.
3. Reboots / restarts re-derive everything from the durable layer.
4. No manual procedure is required for the recovery path under normal failure modes.

If any of those four is missing, the component is fragile, not self-healing.

---

## The reference patterns

### P1. Reconcile against desired state, not against the previous tick

The reconciler reads `ProjectIntent.desired_version` and `ReplicaState.observed_version` and decides what to do based ONLY on those rows. It does not remember "what I did last tick."

**Why:** if the process crashes mid-tick, the next tick re-reads and continues. There is no "we got halfway through" state to lose.

**Counter-pattern:** a GenServer that holds "currently deploying X" in process state. When that process dies, you've lost the deployment.

---

### P2. Idempotent primitives, fired one phase per tick

`Fusebox.ControlPlane.start_vm_for_version(slug, hash, config_hash, opts)` is **safe to call twice** with the same arguments. If the VM is already running at that hash, it returns `:ok` without doing anything.

The reconciler exploits this: each tick re-derives the decision (`:swap_start_new` / `:swap_health_check_new` / etc.) and fires the corresponding primitive. If the primitive is idempotent, retries are free.

**Why:** transient errors (timeouts, RPC blips, brief Patroni outages) don't compound. The next tick tries again.

**Counter-pattern:** `apply_version` that does start + migrate + health + register_haproxy + stop_old in one opaque RPC. A 60s timeout could mean "the migration is still running and might succeed" or "the migration failed and the VM is gone." Phased + idempotent kills that ambiguity.

---

### P3. Re-derivable, never reconstructed from memory

After a fusebox restart, `Fusebox.Autostart` reads `recovery.json` files in `/var/lib/firecracker/instances/<vm>/` and re-adopts the running VMs. The GenServer state is *rebuilt* from on-disk facts.

**Why:** fusebox itself must be restartable without losing track of VMs. A crash that loses VM state would mean a 5-min reaper sweep killing live VMs (which is exactly what happened in the 2026-05-12 outage).

**Counter-pattern:** state held only in `:ets` / GenServer with no on-disk shadow. A crash = data loss.

**Sharpening:** "self-reported" applies to **kernel reality**, not subsystem caches. `Fusebox.KernelTruth` reads `/proc/*/cmdline` for `firecracker --id <name>` processes. The registry is metadata enrichment, not source of truth (manifest §5.1 #11).

---

### P4. Heart watches the daemon, env watches heart

Erlang's `heart` re-execs `HEART_COMMAND` if the BEAM exits unexpectedly. The env file (managed by `EnvBuilder`) sets `HEART_COMMAND=/opt/app/bin/<release> daemon` and `HEART_BEAT_TIMEOUT=30`.

**Self-healing layers (from the inside out):**

1. The BEAM crashes → heart re-execs the daemon.
2. The VM crashes → Fusebox detects `:not_running` via kernel truth → `Fusebox.OpsCenterWatchdog` / reconciler restarts.
3. The host reboots → `fusebox.service` autostarts → `Fusebox.Autostart` re-adopts → reconciler re-converges.
4. The host is destroyed → rebuild from Ansible + `setup-cluster-networks.yml` → distribute artifacts from peer → done.

**Critical contract (manifest §5.1 #18):** `-heart` is gated to `daemon*`/`start*` modes only via `rel/env.sh.eex`. Never put it unconditionally in `rel/vm.args.eex` — `bin/<release> eval` will inherit it and spawn phantom daemons (the 2026-05-11 outage).

---

### P5. After-action changes drive convergence

When a `BuildArtifact` row reaches `:ready`, the `PromoteIntentOnReadyArtifact` after-action sets `ProjectIntent.desired_version`. The reconciler observes drift on the next tick and converges.

**Why:** the build agent doesn't have to know about the reconciler. It writes one fact (artifact is ready), the after-action chains, the reconciler reacts.

**Counter-pattern:** the build agent calls "deploy now" RPC. Now two systems are coordinating, and any failure can desync them.

---

### P6. Health checks answer ONE question

`/health` answers: "is the endpoint bound and accepting connections?" Nothing else.

**Why:** HAProxy uses `/health` as a liveness probe. If `/health` also checks the DB, a single Patroni failover blip yanks the backend for 30s of user-visible 503s (the 2026-05-18 outage).

**Required contract** (Playbook P6 below; origin: [Incident 2026-05-18](../incidents/2026-05-18-lnzme-503s.md)):

- `/health` returns 200 if Phoenix is bound.
- DB health is observable on `/drift` and via `OpsCenter.Domain.ReplicaState`, NOT on `/health`.
- Custom checks registered via `config :ops_center_runtime, health_checks: [...]` are **informational by default since ops_center_runtime 0.5.0** — they appear in the `checks` map but don't flip the top-level `status` or HTTP code. Opt into strict mode (`custom_checks_mode: :strict`) only when you genuinely want a readiness probe.

---

### P7. The control loop is the slowest moving part

`Reconciler.Loop` is a GenServer with debounce 250ms + periodic 30s + PubSub subscription. It rebuilds its in-memory cache from the DB on every tick.

**Required defenses (manifest §5.1 #9):**

- `safe_read/1` + `safe_read_one/1` wrap raises and exits. The loop logs and returns the unchanged state.
- `DriftLive` does the same. A partial table is better than a 500.
- Reactive + Shadow (Oban) both evaluate. Either converging is sufficient (manifest §5.1 #14 — coming).

**Counter-pattern:** a control loop that pattern-matches `{:ok, _}` on a DB query and crashes on `{:error, _}`. The supervisor re-fires `:reevaluate_all`, which crashes again, which self-DDoSes Patroni (the 2026-05-03 cascade).

---

### P8. Operator escape hatches stay alive when the control loop is sick

When the reconciler is unhealthy, the operator still needs to:

- Pause a project (`ProjectIntent.paused = true`).
- Roll back to a previous artifact (`desired_version = <old_hash>`).
- Dispatch a primitive directly (manifest §5.1 #15 — `/drift` per-row buttons).

These paths MUST NOT depend on the reconciler. Pause writes a fact; rollback writes a fact; primitive dispatch calls the actuator directly with the same idempotency guarantees.

The 2026-05-03 incident proved the only working escape was SSH + `fusebox-ctl`. Manifest §5.3 amendment makes this first-class.

---

### P9. Heartbeats include time, not just state

`Fusebox.HeartbeatPump` POSTs every 30s. `OpsCenter.Runtime.HeartbeatSender` POSTs every 60s. Each carries `last_heartbeat_at`.

**Self-healing implication:** an absent heartbeat is a fact. After `HeartbeatWatchdog` notices the gap, `ReplicaState.health` flips to `:down`. The reconciler's `AllReplicasDown` rule fires.

**Counter-pattern:** treating "no heartbeat" as "fine, probably busy." That's how you stay in a broken state forever.

**Sharpening (B-978, three incidents):** an absent heartbeat is a fact about the *channel*, not yet a fact about the *app*. Before a self-heal may read silence as death, it must establish that it could have heard the app at all. fusebox posts every host's telemetry **and** every VM's heartbeat through that host's own `be_ops_center` backend, so one dead backend silences the whole host at once — and on 2026-08-07 the control plane read that as six dead applications and stopped all six in twenty seconds. They were healthy. So the verdict space is three-valued: `:ok`, `:dead`, and **`:unknown`** — and manifest §1.6 (visibility before action) forbids actuating on `:unknown`. `Reconciler.Loop` holds `:await_reporting_path` while the host's control-plane edge has no healthy backend.

Note which backend. Gating on the *project's own* edge is the intuitive reading and it is wrong: a genuinely dead app is exactly what drives its own backend to zero, so that check would disable the self-heal precisely when it is needed (a single-host project could never be recreated again). The correct signal is the **reporting** path — independent of the app being judged.

**Correction (B-982): it is the GUEST heartbeat that is coupled, not fusebox's.** The paragraph above says fusebox posts "every VM's heartbeat" through the local edge. It does not, and the distinction is the whole mechanism. `Fusebox.HeartbeatPump` has bypassed that backend since B-142 — it posts direct to each local ops_center VM's fc-bridge IP. What travels the coupled path is the **in-VM** `HeartbeatSender`, because every guest image pins `ops-center.example.com` to its own host's gateway (`/etc/hosts`, B-078). And `recreate_app_dead` judges `app_last_heartbeat_at`, which *only the guest writes*.

That asymmetry is not incidental to the incident — it is the precondition for it. The reconciler reaches the recreate branch only when the **pump** heartbeat is fresh and `health: :ok`. Fusebox being heard while the guests are not is precisely what makes "every app on this host is dead" a constructible verdict. A bypass that covers the monitor but not the monitored does not remove the coupling; it *enables* the false verdict.

### P10. A liveness signal must not travel through the thing whose health it reports

The general rule behind P9's sharpening, and the fix for its cause (B-982).

If the only evidence that X is alive arrives over a channel X's own health determines, then "no evidence" and "X is dead" are indistinguishable — and any self-heal built on it will amplify a channel fault into a fleet action. Bounding that (a gate, a circuit breaker) is worth doing and B-978 did it. It is not the same as removing it.

The fix is a second, *independent* measurement — not a second opinion. `Fusebox.AppLivenessProbe` asks each VM's app the same question the guest heartbeat answers, but from the host, straight down the fc-bridge, touching no HAProxy, no DNS and no `/etc/hosts`, and reports it on the pump heartbeat (which already bypasses the edge). `Reconciler.Loop` then holds `:await_app_attested` rather than recreating a VM the host has just seen serving.

Three constraints on any measurement added this way, all of which cost something to get wrong:

* **It refutes; it does not assert.** A positive reading may block a destructive action. It must never *cause* one, and it must never satisfy a convergence check. Otherwise you have two sources of truth that can disagree about the same fact, and the next incident is about which one lied.
* **Absence must be inert.** No reading, a stale reading, a negative reading, an older agent that does not send one — every such case must fall through to exactly the prior behaviour. A signal whose absence changes behaviour has made liveness *less* reportable, which is the opposite of the goal.
* **It must not need the thing it is replacing.** B-978's gate reads the host's HAProxy, so it is permanently `:unknown` on server6/server7 and fails open there. A measurement that depends on the same subsystem inherits the same blind spots.

**Counter-pattern:** improving the reliability of the *monitor's* channel while leaving the *monitored* on the coupled one. That widens the window in which the monitor is heard and its subjects are not — which is the exact condition the storm needs.

---

## Anti-patterns (refuse on review)

### A1. "Just retry forever"

A loop with no backoff, no cap, no surface signal. The 2026-05-03 cascade had this shape: `Reconciler.Loop` crashed, supervisor restarted, crashed again, repeat 1000+ times in 30s.

**Correct:** bounded retries with exponential backoff, error logging at each attempt, a circuit that opens after N failures and surfaces on `/drift`.

**Variant — "retry forever with a dead credential."** A restart loop that reuses an input which can *only* become invalid (not valid) over time has no path to success. The 2026-06-03 cafemanager wedge had this shape: the per-VM boot token has a **60s TTL** and `heart` reuses the same expired token file on every restart, so once the first bootstrap misses its window the VM crash-loops forever (only `run_erl: Erlang closed the connection`, no app logs). A short-lived credential consumed inside a restart loop MUST be re-minted on each restart (B-069), or the loop is a trap. See `docs/incidents/2026-06-03-haproxy-frontdoor-and-cafemanager-bootstrap.md`.

---

### A2. "Inferred state"

Code that says "we think this is running because the last build succeeded." No. Read kernel truth (`/proc/*/cmdline` for VMs; `Process.whereis/1` for in-VM processes; `Node.list/0` for cluster).

---

### A3. "Manual recovery is documented"

If the recovery procedure is "SSH and run these commands," it isn't a recovery procedure. It's a bug report.

**Acceptable:** a playbook (`infrastructure/playbooks/rebuild-build-vm.yml`) that codifies the procedure, runnable by `ansible-playbook`. If a human can run it, the code can too.

---

### A4. "Health check passes; we're fine"

A green `/health` is a precondition, not a sufficient condition. The 2026-05-12 cluster outage had every VM passing `/health` (Phoenix was bound) but cluster distribution silently dropped unicast frames (`learning off, flood off` + no FDB entries).

**Required:** `/health` plus cluster reporting (`OpsCenter.Runtime.HeartbeatSender` reports `cluster_peers`), plus `Fusebox.PeerWatcher` for host-level cluster, plus `/drift` for the operator-visible aggregate.

---

### A5. "I'll add the fix as a one-liner in /etc/"

If a fix is a one-line edit to `/etc/`, it belongs in an Ansible role. The next reboot or playbook run will overwrite your edit anyway — better to encode the fix where it survives.

---

### A6. "Convergence is too slow; let me short-circuit"

The phased swap takes ~5 ticks (≈30–60s). If you find yourself wanting to skip a phase, the right move is to fix the slow primitive or to widen the grace window (`health_check_grace_seconds`). Never bypass the phase machinery — half-success is worse than slow success.

---

### A7. "One dead thing, one repair" — an unbounded fan-out

A self-heal that acts per (project, server) has no idea how many siblings it is acting on in the same window. `recreate_app_dead` stopped six projects on server5 in twenty seconds on 2026-08-07; the per-placement `pg_try_advisory_xact_lock` in `invoke_actuator/2` did not constrain it, because that lock serialises **one** placement's dispatches and says nothing about a fan-out across six different projects on one host. It is not a rate limit and was never intended as one.

**Required:** any destructive self-heal needs a **blast-radius bound at the level the blast actually spreads** — for VM recreates, per host. A real app-death event is a per-project accident; several on one host inside minutes is a host-level story, and a host-level story is a page, not an actuation (manifest §1.5). `Reconciler.Loop` holds `:await_recreate_breaker` past the cap and `Monitoring.Rules.RecreateSuppressed` alerts.

Two properties keep this a bound and not a stop (cf. A1 in reverse): the window **rolls**, so the breaker re-closes on its own once the burst ages out, and the hold is visible on `/drift` and alerted rather than silent. A breaker that never re-closes is just an outage you chose.

Count from a **shared** table, not process state. Since B-3256 only the Oban peer leader's `Reconciler.Loop` evaluates and actuates (`Loop.actuating_node?/0`), but leadership moves on a handover or a node restart, and an in-memory counter resets with it: it misses exactly the fan-out you are trying to bound.

**One actuator per placement (B-3256).** Two guarantees, both needed. (1) Only the leader evaluates, so a decision is dispatched once, not once per node: before this, both nodes dispatched every swap phase from the same snapshot and only idempotent Fusebox primitives hid it. (2) The per-placement `pg_try_advisory_xact_lock` in `Reconciler.Dispatch` still serialises actuation during the overlap of a leadership handover. A side effect inside an actuation that must happen once per seat (capability-grant issuance) takes its OWN blocking per-seat lock (`CapabilityGrants.issue_or_existing/2`) rather than relying on either.

---

## Designing a new self-healing component

Checklist for any new GenServer / Oban job / actuator primitive:

- [ ] Desired state lives in a DB row, not in process state.
- [ ] The primitive is idempotent (R6 of [01-hard-rules.md](01-hard-rules.md)).
- [ ] Failures are observable on `/drift` or via a typed audit row.
- [ ] Recovery requires no human action under "normal" failures.
- [ ] The component has a stop-the-world escape hatch (`paused`, `disabled`, route flip).
- [ ] Reboot doesn't lose work-in-progress (either no in-progress state, or it's persisted).
- [ ] A runbook documents what an operator does when this component is sick.

If you can't check all seven, the design isn't self-healing yet.

---

## Recovery playbook inventory

These are the codified recovery paths (run via `ansible-playbook`):

| Playbook | What it recovers |
|---|---|
| `playbooks/rebuild-build-vm.yml` | Build agent rootfs+sidecar corruption (the 2026-05-22 case) |
| `playbooks/recover-vm-taps.yml` | Orphaned VM taps after `firecracker-network` restart |
| `playbooks/apply-firecracker-network.yml` | Re-render the firecracker-network unit + sweep legacy DNAT (B.9 from onboarding) |
| `playbooks/restore-bridges.yml` | systemd-networkd recovery after bridge teardown |
| `playbooks/restart-fusebox-vms.yml` | Bulk restart of fusebox-vm-* services |
| `playbooks/fusebox-clean-restart.yml` | Lazy-unmount stale fusebox env dirs + daemon-reload + restart |
| `playbooks/restore-build-agent.yml` | Re-render build_agent unit + start |
| `playbooks/retire-project-vxlan.yml` | Tear down a per-project VXLAN bridge after migration |
| `playbooks/harden-network.yml` | One-shot for the network-perfect-world items 1-4 |

If a new failure mode emerges that you can't recover via one of these, **add a playbook**. Don't recover by hand.
