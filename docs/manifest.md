# OpsCenter Manifest

**Status:** Authoritative contract for all future development
**Last revised:** 2026-12-17 (amendments are dated inline; host examples use reference-install names, addressing is `serverN`-derived via `OpsCenter.Topology`)
**Successor to:** `docs/future-architecture.md` (kept as design history)

This is the standing contract for the OpsCenter control plane. Every future change must respect the principles, component boundaries, and invariants below, or explicitly amend this document. If a piece of work would violate the contract, that work needs a manifest update first; otherwise it is out of scope.

The historical design narrative — why we left the imperative-pipeline world, how the resources were scaffolded, what the migration phases were — lives in `docs/future-architecture.md` (sections 1–10) and the implementation log below it. Read it once for context. Use this manifest for everything else.

---

## 1. Core Concepts

These are the load-bearing ideas. Everything in the system is a consequence of them.

### 1.1 Declarative desired state

A deploy is a database row, not a procedure. The webhook records *what should be running*; nothing else. The reconciler is the only process that turns desired state into reality.

> **Rule:** No subsystem outside the reconciler is permitted to mutate runtime infrastructure. Webhooks, the build agent, secret edits, and operator actions all reduce to writing facts (intent rows, artifact rows, queue rows). If a feature wants to "trigger a deploy," it instead updates desired state and lets convergence happen.

### 1.2 Reconciliation, not orchestration

Convergence is achieved by two parallel loops that read desired vs observed state and call a small set of idempotent primitives until they agree. There is no long-lived state machine, no per-deploy coordinator, no "rollback transaction." A failure means the next tick re-evaluates and tries again.

> **Rule:** Mechanical primitives must be idempotent and synchronous. Calling `apply_version(project, server, hash, config_hash)` twice with the same arguments must produce the same observable result. Async fire-and-forget workflows are forbidden in the control loop; they hide partial-failure state.

> **Sharpening (B-627, 2026-07-15): reconciliation is not VM-shape-only.** The desired-vs-observed convergence discipline applies to EVERY divergence class the control plane owns — not only a VM's version/config/placement. Routing (a loaded HAProxy backend IP vs the replica's `observed_ip`), host storage (a ZFS snapshot/golden set vs a keep-policy), and kernel-vs-registry drift are all "desired vs observed" facts. A condition a monitoring rule can DETECT but only a human can currently FIX is a *reconciliation gap*, not a monitoring feature. Such conditions are converged by a **Converger** (§2.12) — never by a monitoring rule mutating infrastructure (that would violate §1.1), and never by a "self-corrects eventually" background job (§5.3). The 2026-07-15 session made the cost concrete: excellent detection everywhere (HaproxyBackendStale fired in ~1 min), but a stale-backend 503, a meili-snapshot host-OOM, and an orphan replica row each waited on a human because the *action* half of the loop was absent.

Every build produces a content-addressed artifact at a canonical path — a release **tarball** `<sha256>.tar.gz` (default since B-120, 2026-06-08) or, on the legacy path, a baked `<sha256>.ext4`. `BuildArtifact.artifact_kind` (`:tarball` | `:image`) records which. Hashes are immutable; mutable refs (`-current.ext4` symlinks, "latest" pointers) are banned from the new code path.

> **Rule:** `ProjectIntent.desired_version` is always an artifact hash, not a tag/branch/timestamp. A VM is started by hash. Distribution is "copy this hash to that server." Garbage collection is "drop hashes not referenced by any current intent."

> **Amendment (B-120, tarball distribution, 2026-06-08):** The content-addressed artifact is the ~100 MB release **tarball**, not the ~8 GB baked image. The **bootable image is a deterministic local *derivation*** of `(tarball, named prebaked base)`: Fusebox assembles `<slug>_<hash>.ext4` on each host from that host's daily-prebaked `{slug}-prebaked.ext4` base plus the distributed tarball (`DefaultAdapter.assemble_from_tarball` / `boot_image_path/2`). The derived image is per-hash-cached, never leaves the host, and is rebuildable from the tarball — so it is **not itself an addressed artifact** and is not distributed or GC-tracked. "Distribute hash X" copies the *tarball*; "start a VM by hash X" means "assemble (if absent) then boot `<slug>_<hash>.ext4`." `present_on_servers` tracks the distributed artifact (tarball or, legacy, ext4). **Corollary (learned the hard way):** any code that derives identity from the image *path* must parse the `<slug>_<hash>.ext4` shape, not assume `<hash>.ext4` — the omission pinned `observed_version` and swap-looped example_app (2026-06-08 incident; fusebox `a2fe808`).

> **Carve-out (build_agent cache, added 2026-05-19):** The build_agent VM's *build cache* — `/build/_build`, `/build/.hex`, `/build/.mix`, `/root/.asdf` — is the system's one documented mutable-runtime-state exception. It is mounted from a host-side sidecar volume declared in Ansible (`/var/lib/build_agent/cache/`), sized, and reproducible from public package registries (`hex.fetch`, `asdf install`). It is a *cache*, not a source of truth; clearing it costs build time, not correctness. Reproducibility holds because every entry can be regenerated deterministically. Treat anything else mutable in the system as a §1.3 violation. See §2.2 for the full lifecycle. **Amendment (B-188, cache on ZFS zvol, 2026-06-13):** on the ZFS hosts the build cache is a **zvol** (`rpool/build/cache`, attached as `/dev/vdb`), not the loose `build_agent_cache.ext4` file. The carve-out is unchanged in *kind* (still the one mutable-state exception, still reproducible from public registries) but the substrate is now snapshot/`send`-able (host evacuation, B-185) and free of the loop-mount corruption footgun (the 2026-05-22 incident). Size lives in `roles/zfs` (`zfs_zvols`), not a grown ext4 file; fusebox-user `e2fsck` access is granted by a label-scoped udev rule.

### 1.4 Self-reported observed state

Reality reports itself. The bare-metal Fusebox host scans its running VMs and POSTs heartbeats with the actual artifact hash; the in-VM application reports app-level health and cluster peers. OpsCenter never *infers* what is running.

> **Rule:** A field in `ReplicaState` has exactly one writer (Fusebox or in-VM). The two heartbeat sources do not overlap. If a future feature needs more observed state, define which side owns it before adding the column.

> **Sharpening (post-2026-05-03):** "Self-reported" applies to **kernel reality**, not subsystem caches. Twice on 2026-05-03 the OpsCenter reconciler converged on phantom VMs because Fusebox's in-memory `VMRegistry` (a Phoenix.PubSub-backed cache) had drifted from the kernel process table. `Fusebox.HeartbeatPump` now reads `/proc/*/cmdline` for actual `firecracker --id <name>` processes; the registry is metadata enrichment only. Any layer that observes a fact MUST observe the lowest available source of truth. See §5.1 #11.

### 1.5 Self-healing infrastructure

Hosts are not pets. The cluster overlay (mgmt VXLAN, per-project bridges/VXLANs), the firewall, and the systemd units are declarative on disk; a reboot recreates them with no human intervention. Where state is in memory only (VM processes, in-flight builds), the reconciler restores it from the desired-state record on the next tick.

> **Rule:** Any new infrastructure resource must be reboot-safe by construction (Ansible role + persistent declaration). "Run this command after a reboot" is not an acceptable design.

### 1.6 Visibility before action

The drift dashboard is the canonical view of system state. Anything an operator might want to act on must appear there *before* an automated reaction touches it. Banners, status pills, and decision rows exist so a human can override or pause.

> **Rule:** Any new automated mutation must surface the underlying signal on `/drift` first; "silent self-correcting" features need an off-switch and a status pill.

### 1.7 Placement is desired state

A project's *set of VMs* — which roles run, how many, on which hosts — is itself declarative desired state, not a consequence of a deploy procedure. The reconciler converges the **set** (create the VMs that should exist, drain + remove the VMs that should not) exactly as it converges each VM's version and config. Today the set is implicit in `ProjectIntent.replica_servers` (one VM per server, uniform role/size/pin) and only *creation* is reconciled (cold-start, B-172); *removal* has no path — dropping a server leaks a running VM (`OrphanVmReaper` only alerts, it does not stop VMs). First-class placement closes that: the desired set is `Placement` rows (expanded from a higher-level `Project.composition` of role-specs), observed placements are Fusebox-reported per VM, and the reconciler emits `:place` / `:unplace` decisions to make them agree.

> **Rule:** The desired placement set is a database fact with exactly one writer (operator / composition expander); the observed placement set is self-reported by Fusebox (§1.4). Scaling, co-locating, or removing a VM is a write to the desired set, never an imperative call. Removal converges through the same idempotent primitives and gates as a swap (drain → `stop_vm`), is visible on `/drift` before it acts (§1.6), and never removes the last serving replica of a role. Staged build + status in §5.1 #32.

---

## 2. Components and their roles

The system has ten standing components. Each has a single, narrow responsibility. The interfaces between them are stable; internals are free to change.

### 2.1 GitHub webhook handler

- **Lives in:** `OpsCenterWeb.Api.GithubWebhookController`
- **Owns:** Translating "main was pushed" into a `ProjectIntent.desired_source_ref` write and a `BuildQueue` row.
- **Does not:** Build, deploy, contact Fusebox, touch HAProxy, or mutate any VM. Idempotent on `(project, source_ref)`.
- **Failure mode:** A webhook drop means the build never starts. Retried via GitHub's redelivery and operator UI.

### 2.2 Build agent (`build_agent` OTP app, separate repo)

- **Lives in:** Build VM at `172.20.1.11` (server1 fc-bridge), code at `your-org/build_agent`.
- **Owns:** Compiling code, producing `.ext4` artifacts, registering them with OpsCenter.
- **Pulls work:** `BuildAgent.QueuePoller` polls `POST /api/internal/build-queue/claim` every 5s.
- **Reports outcome:** `mark_build_done(queue_id, hash)` or `mark_build_failed(queue_id, error)` with exponential-backoff retry on transport errors. The queue endpoints are idempotent.
- **Does not:** Decide what to deploy, push to a host directly, or touch HAProxy. Image placement is delegated to Fusebox.

**Lifecycle (first-class, mirrors any other project — added 2026-05-19):**

- **Rootfs:** prebaked Alpine + asdf + Erlang/Elixir toolchain base (`build_agent-prebaked.ext4`, rebuilt nightly by `prebake-images.timer` alongside other project bases), with a content-addressed release tarball injected on top. The release `.ext4` is a regular `BuildArtifact` row.
- **Build cache:** a ZFS **zvol** (`rpool/build/cache`, attached as `/dev/vdb`; B-188) holding `/build/_build`, `/build/.hex`, `/build/.mix`, `/root/.asdf` (+ `/root/.ssh`, `/etc/ssh`). Created/sized by `roles/zfs`; explicitly carved out of §1.3 (see the §1.3 build_agent-cache carve-out + its B-188 amendment). Was a loose `build_agent_cache.ext4` file pre-2026-06-13.
- **Self-deploy:** every build_agent update flows through the standard pipeline — a GitHub push to `your-org/build_agent` triggers a webhook, the in-flight build_agent claims the build from its own queue row, produces a new `.ext4`, registers it, the reconciler observes the new `desired_version`, and Fusebox runs the same phased swap as any other project. Mirror of Fusebox's own self-deploy story (§2.8). Idempotent primitives in §3.4 apply unchanged.
- **Bootstrap:** the first build_agent artifact must come from outside the build_agent because no build_agent yet exists. `mix opscenter.build_agent.bootstrap <git_sha>` (run on a developer machine with a musl Alpine container or VM) cross-compiles the release, scps the resulting `.ext4` to server1, POSTs `/api/internal/artifacts` to register the hash, and sets `ProjectIntent.desired_version`. The reconciler takes over from there. One-time at provisioning; second time only after a catastrophic loss of all build_agent state (e.g. the 2026-05-19 network migration). Procedure lives in `infrastructure/runbooks/build-agent.md`.
- **Reboot recovery:** `Fusebox.Autostart` re-adopts the build_agent VM from `recovery.json` (same path as other VMs). The sidecar cache volume is re-mounted from the declared Ansible path. No human intervention required for a clean reboot.

### 2.3 Build queue + claim

- **Lives in:** `OpsCenter.Domain.BuildQueue` resource + `OpsCenter.ControlPlane.BuildClaim` SQL.
- **Invariants:** At most one `:building` row per project at any time (`FOR UPDATE SKIP LOCKED` per-project guard); FIFO across projects (`ORDER BY inserted_at ASC`).
- **Failure mode:** A zombie `:building` row blocks the queue for that project. Mitigated by build-agent retry; needs a stale-row reaper for the long tail (see §5).
- **Claim is idempotent per worker (added 2026-08-05, B-926).** `claim_next/1` first re-offers any `:building` row already `claimed_by` the polling worker, and only then selects a `:queued` one. A claim is a state transition whose acknowledgement can be lost — an ops_center deploy swapping the control plane mid-poll is enough — and before B-926 the resulting row was unreachable in both directions (no longer `queued`, and blocking its own project), so the queue stalled until `StaleBuildReaper`'s 90-minute age bound. This makes `claim` keep the §2.2 "the queue endpoints are idempotent" promise that `done`/`failed` already kept, and satisfies §4 invariant 2. **The wire contract (§3.2) is unchanged** — the request body is still `{worker_node}`; only the server's selection rule widened.
  - **The re-offer is a pure read.** It takes a row lock and returns the row; in particular `claimed_at` is NOT refreshed, so `StaleBuildReaper` still measures from the original claim and remains a hard floor that repeated re-offers cannot push out.
  - **Load-bearing assumption:** `BuildAgent.QueuePoller` has a single in-flight slot and does not claim while it is occupied, so a poll is an assertion of idleness. Adding a second slot, or polling mid-build, would make an unconditional re-offer hand a worker a build it is already running; the poll would then have to carry the agent's current build id, and that WOULD be a §3.2 change requiring an amendment. build_agent's `test/build_agent/queue_poller_idle_only_test.exs` is the tripwire.

### 2.4 Build artifacts

- **Lives in:** `OpsCenter.Domain.BuildArtifact` resource + `Fusebox.ControlPlane.register_artifact/3`.
- **Owns:** The (project, hash) → file mapping, `artifact_kind` (`:tarball` default | `:image` legacy), status (`:building`/`:ready`/`:failed`/`:gc_eligible`), and `present_on_servers` set.
- **Kind (B-120):** `:tarball` — the distributed artifact is `<hash>.tar.gz`; Fusebox assembles the bootable `<slug>_<hash>.ext4` per-host at start (the image is a local derivation, not an artifact — see §1.3). `:image` — legacy path (`build_agent :legacy_ext4_bake`), where the artifact *is* the bootable `.ext4`. `present_on_servers` tracks the distributed artifact regardless of kind; the scanner matches the full multi-part `.tar.gz` suffix (a `Path.extname`-style match drops it — 2026-06-08 incident, fusebox `535538a`).
- **Append-only.** A hash that has been observed `:ready` is never re-built; the same hash on a different server is achieved via distribution, not rebuild.

### 2.5 Project intent

- **Lives in:** `OpsCenter.Domain.ProjectIntent` resource.
- **Owns:** The single declarative answer to "what should be running for project X?"
- **Two-stage versioning:** `desired_source_ref` is set on every webhook; `desired_version` (the artifact hash) is promoted only when a `BuildArtifact` for that source_ref reaches `:ready`.
- **Operator levers:** `paused`, `desired_version` (rollback), `replica_servers`.

### 2.6 Reconciler

- **Lives in:** `OpsCenter.ControlPlane.Reconciler.{evaluate, Loop, Decision}` and the `ReconcilerShadowRun` Oban worker.
- **Two parallel loops:**
  - **Reactive Loop** (GenServer, debounce 250 ms, periodic 30 s): subscribes to `:intents`/`:replicas` PubSub, holds an in-memory cache keyed by `{decision, desired_version, desired_config_hash}`, never short-circuits `:apply_*` decisions.
  - **Shadow Run** (Oban, every minute): evaluates every pair regardless of cache state, writes a `ReconcilerDecision` row every tick. Liveness time series.
- **Mode flip:** `:shadow` (logs only) ↔ `:authoritative` (calls actuator). Production runs authoritative.
- **Output:** `ReconcilerDecision` rows (audit) + actuator invocations (action).

### 2.7 Actuator (Reconciler ↔ Fusebox bridge)

- **Lives in:** `OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox`.
- **Owns:** Translating reconciler decisions into Fusebox RPC calls (`apply_version`, `apply_config`).
- **Pre-flight gates:** artifact must be `:ready`, must be `present_on` the target server (auto-dispatches distribution if not), Fusebox node must be reachable. Failures return `{:error, reason}`; the reconciler retries next tick.
- **Does not:** Hold state, retry internally, or run async tasks. One call → one outcome.

### 2.8 Fusebox (BEAM host daemon, separate repo)

- **Lives in:** `your-org/fusebox`, deployed as `fusebox.service` on every bare-metal host.
- **Owns:** Direct interaction with Firecracker, HAProxy, the host filesystem, and the artifact store. Exposes a small idempotent API:
  - `Fusebox.ControlPlane.start_vm_for_version(slug, hash, config_hash, opts)` — phase 1 of the swap (write env, inject image, start VM, start app). Does NOT touch HAProxy and does NOT stop any existing VM. Idempotent on `(slug, hash)`.
  - `Fusebox.ControlPlane.health_check_vm(slug, hash, opts)` — phase 2. Probes the named VM's `/health`. Idempotent.
  - `Fusebox.ControlPlane.stop_vm_for_version(slug, hash, opts)` — phase 5 reaper. Stops the named VM (idempotent: missing scope → `:ok`).
  - `Fusebox.ControlPlane.apply_config(slug, config_hash, opts)` — env regen + restart on the current VM (no swap).
  - `Fusebox.ControlPlane.register_artifact(slug, hash, opts)`
  - `Fusebox.ControlPlane.distribute_artifact(slug, hash, peer_node, opts)`
  - `Fusebox.HAProxy.register_service(service_def)` / `deregister_service/1`
  - `Fusebox.HeartbeatPump` — periodic POST of `(slug, server_name, vm_name, observed_version, observed_config_hash)` derived from running VMs + `/etc/firecracker/<slug>.env`.
  - **Security monitoring (added 2026-05-26, `docs/host-security-monitoring.md`):**
    - `Fusebox.Security.PeriodicScanner` — single GenServer, 60s tick, runs five scan functions: process scan (via `KernelTruth.scan/0` + whitelist diff), network scan (`/proc/net/tcp` parsing), file integrity scan (SHA-256 hash + Mnesia baseline), SSH auth scan (auth.log brute-force detection), config drift scan (on-disk config vs Ansible-declared reference).
    - `Fusebox.Security.EventBuffer` — dedup + batch security events, forward to OpsCenter and VictoriaLogs.
    - `POST /falco/events` route in existing `HttpRouter` — receives Falco eBPF alerts, normalizes to `SecurityEvent` struct.
    - Writer of periodic host state snapshots. Falco (§2.10) is the writer of real-time syscall events.
  - **Mnesia local database (added 2026-05-26):** Zero-dependency persistent storage using OTP Mnesia. `disc_copies` tables replicate across both Fusebox nodes via BEAM distribution. Tables: `fim_baseline` (FIM path → hash + stat), `ssh_auth_state` (byte offset + IP counters), `security_events` (event history), `present_artifacts` (on-disk artifact inventory, manifest §5.1 #7). Deploy-time reconnection handled by `Fusebox.DB` wrapper with retry on `{:aborted, :no_exists}` and versioned schema migrations. Telemetry: `mnesia_cluster_health` event every 30s.
- **Does not:** Read OpsCenter resources, decide *whether* to act, sequence the swap, or maintain its own desired-state store. It is a library of host primitives, not a controller. The reconciler drives the swap one phase per tick.

### 2.9 Operator surface

- **Drift dashboard** (`OpsCenterWeb.DriftLive`): canonical view. Per-project per-replica desired vs observed, reconciler decision, actuator outcome, peer health. Subscribes to PubSub; updates without polling.
- **Mission Control** (`OpsCenterWeb.MissionControlLive`, `/`): status strip, ranked situations with ownership and evidence, "needs you", automation at work, what changed (B-2495).
- **Dashboard** (`OpsCenterWeb.DashboardLive`, `/dashboard`): active alerts, node status, application health, health checks, alert history. Acks (with reason, B-1538) are made through the MCP `acknowledge_alert` / `extend_alert_ack` / `clear_alert_ack` tools and the phone API; the old Surveillance page (`MonitoringLive`) was unrouted on 2026-04-02 and deleted on 2026-11-07.
- **SLO Attainment** (`OpsCenterWeb.SloAttainmentLive`): per-SLI attainment %, SLO target, budget remaining, per-scope breakdown. Grounded in ETS-backed `SliWindow` data.
- **Incidents** (`OpsCenterWeb.IncidentsLive`, `OpsCenterWeb.IncidentLive`): list of auto-generated post-incident drafts with review/edit/publish workflow.
- **Per-project pages**: pause, resume, set `desired_version`.
- **Runbooks** (`infrastructure/runbooks/*.md`): the *only* place where operator-facing recovery procedures are written. Code comments and Slack threads do not count.
- **Security** (`OpsCenterWeb.SecurityLive`, added 2026-05-26): event timeline, file integrity baseline management, process whitelist viewer, SSH auth log viewer. Per-host security posture pills on `/drift`.

### 2.10 Falco (eBPF daemon, added 2026-05-26)

- **Lives in:** Installed as `falco.service` on every bare-metal host. Managed by Ansible role `infrastructure/roles/falco/`. Single binary, eBPF-based syscall tracing via modern BPF (CO-RE).
- **Owns:** Real-time detection of host-level security events via syscall tracing. Writer of real-time syscall security events. Detects: unexpected process execution (H1), critical config file writes (H2), privilege escalation (H3), unexpected outbound connections (H4), kernel module loading (H6), crypto miner indicators (H7), eBPF abuse (H7).
- **HTTP output:** POSTs JSON alerts to Fusebox's existing Bandit HTTP server (`http://127.0.0.1:9090/falco/events`). Falco's `http_output` has built-in retry with bounded queue; if queue overflows, events are dropped (acceptable — PeriodicScanner catches what Falco misses).
- **Rules:** Custom rules for bare-metal Firecracker hypervisor hosts at `/etc/falco/rules.d/firecracker-host.yaml`. Process whitelist (`host_allowed_binaries`) is defined as a single Ansible variable and rendered to both Falco rules and `/etc/fusebox/security/process_whitelist.json`.
- **Does not:** Inspect packets, perform vulnerability scanning, or take automated blocking actions. Detection-only.
- **Failure mode:** Falco down → no real-time syscall events. Detected by `FalcoSilent` alert rule (S8). PeriodicScanner provides defense-in-depth coverage.
- **Footprint:** ~80MB installed, ~50MB RAM, 1-3% CPU. Runs as root (required for eBPF `CAP_BPF`/`CAP_SYS_ADMIN`).

### 2.11 Read-only project-DB query broker (added 2026-07-09, B-525)

- **Lives in:** `OpsCenter.Infrastructure.ProjectQuery` + a generic Ash action `run_project_query` exposed as an MCP tool. Full design: `docs/project-db-query.md`.
- **Owns:** Executing an agent-supplied SQL query against a *tenant* project's database, addressed by project slug, strictly read-only. Resolves slug → `Project` row → DB name + PgBouncer host (`OpsCenter.Topology.pgbouncer_ip`), dials a short-lived `Postgrex` connection as the per-project `<slug>_ro` login role, wraps the query in a `READ ONLY` transaction with a statement timeout, caps rows/bytes, and always rolls back.
- **The fence is Postgres privileges, not SQL parsing.** "SELECT-only / no secrets" is enforced by the `<slug>_ro` role (SELECT-only grants, per-project denylist on auth/secret tables, `default_transaction_read_only = on`, member of nothing) — the SQL guard in the action is early rejection only, never the security boundary. Defeating the guard still hits a role that cannot write, cannot read any table outside its own database (no cross-DB SELECT grants — the default `PUBLIC` CONNECT still allows a *table-less* connection to another DB, a pre-existing fleet property closed by B-539), and cannot read denied tables.
- **Locked to an allow-list.** Only projects flagged `agent_query_enabled` are reachable; a slug that is absent/disabled is refused before any connection opens. **ops_center's own DB is never enabled** (control-plane secrets/users). The agent supplies only `project` + `sql` — host, port, credentials, DB name are all server-derived, so it cannot target an arbitrary host/DB.
- **Does not:** Write, commit, run DDL, reach the `ops_center` DB, or mutate any runtime infrastructure. This is a **read** capability; "no infra mutation over MCP" (the 2026-05-28 DB-access decision) is preserved. Every call writes an audit row (project, API-key→User, sql, row_count, duration) per §4 invariant 6.
- **Failure mode:** A missing/disabled project → refused (no connection). A write attempt → Postgres rejects it (`read-only transaction` / no privilege). A runaway query → `statement_timeout` cancels it. PgBouncer keys pools on `(db, user)`, so `<slug>_ro` has its own pool and cannot starve the app's or workers' connections.

### 2.12 Convergers — non-VM divergence reconcilers (added 2026-07-15, B-627)

- **Lives in:** `OpsCenter.ControlPlane.Convergers.*` (the `HAProxyDeriver`, §5.1 #2/#5, is the first — retroactively) plus purpose-scoped peers on the host where the divergence is host-local (Fusebox: storage/golden-set, kernel-vs-registry).
- **Owns:** Converging exactly ONE non-VM-shape divergence class as a `{observe, desired, idempotent converge}` triple, with the same discipline the Reconciler (§2.6) applies to VM shape. Standing examples: **routing** (loaded HAProxy backend IP → `ReplicaState.observed_ip`), **host storage** (ZFS golden/meili snapshot set → keep-policy), **registry drift** (`KernelTruth` kernel processes → the VM registry / `present_on` inventory).
- **Contract (mirrors §2.6 + §2.7):** each Converger (a) OBSERVES the *lowest* source of truth (§1.4 — HAProxy `show servers state`, `zfs list`, `/proc`, never a cache); (b) computes the desired value from declarative state; (c) on divergence calls an IDEMPOTENT converge primitive (§1.2, §4 invariant 2); (d) surfaces the divergence + last-converge outcome on `/drift` *before* it acts (§1.6); (e) is gated by its OWN mode flag (`:disabled | :shadow | :authoritative`, exactly like `haproxy_deriver_mode`) and is rate-limited so a flapping input cannot hammer.
- **Does not:** touch VM shape — version, config, placement stay the Reconciler's (§2.6); a Converger is not a second path to a swap/recreate. It owns exactly one divergence class (§4 invariant 1 — single writer per class) and never bypasses the Reconciler for anything the Reconciler owns. Conditions that need human judgment (a scraper VNC re-login, a novel wedge) are NOT Convergers — they route to the agent lane (`dispatch_approved_action`, allow-listed + approval-gated), which is likewise never a reconciler bypass.
- **Failure mode:** a Converger crash/mistake is bounded to its class and visible on `/drift`; its off-switch reverts the class to alert-only. A converge is retried next tick; a converge whose return is `:ok` but which did NOT take (verified against the re-observed truth) escalates — it never silently reports success (the 2026-07-15 exampleapp 503: the deriver's input was correct, the reload returned but did not take during concurrent fusebox churn, and nothing re-checked).

---

## 3. Interaction contracts

The boundaries between components are durable. These wire-level contracts must not be broken without an explicit manifest update.

### 3.1 Webhook → BuildQueue

```
github_webhook(payload) →
  upsert ProjectIntent.desired_source_ref
  upsert BuildQueue {project_id, source_ref, status: :queued}   # idempotent on (project_id, source_ref)
```

### 3.2 BuildAgent ↔ OpsCenter

```
POST /api/internal/build-queue/claim {worker_node}
  → 200 {build_queue_id, project_slug, source_ref, ...} | 204 (none eligible)

POST /api/internal/artifacts                                {project_slug, artifact_hash, status, ...}
POST /api/internal/artifacts/:hash/status                   {status}
POST /api/internal/artifacts/:hash/present_on               {server_name}

POST /api/internal/build-queue/:id/done                     {artifact_hash}    # idempotent, retried
POST /api/internal/build-queue/:id/failed                   {error_message}    # idempotent, retried
```

Auth: shared `INTERNAL_API_TOKEN` bearer.

### 3.3 Heartbeats

```
Fusebox.HeartbeatPump (host) →
  POST /api/internal/heartbeat
    per running VM:
    {project_slug, server_name, vm_name, placement_name,                    # B-407 placement label (→ ReplicaState key); "default" pre-co-location
     observed_version, observed_config_hash, health: "ok",
     cgroup_*, psi_*, cgroup_oom_kill,                             # B-117 host-charged consumption
     disk_used_mb, disk_total_mb}                                  # B-190, per-VM from the instance zvol (clone-rootfs VMs)
    bare-metal self (slug "fusebox"):
    {…, host_cpu_pct, host_mem_pct, host_disk_pct}                 # B-170, /proc + `zpool list`; → per-server Metric rows

In-VM HeartbeatSender →
  POST /api/internal/heartbeat
    {project_slug, server_name, vm_name, health, cluster_peers,
     mem_used_mb, mem_total_mb,                                    # B-052, optional (guest memory)
     mem_available_mb,                                             # B-149, optional (guest /proc/meminfo MemAvailable)
     migrations_pending}                                           # B-103, optional; observed_*/disk_* OMITTED
```

The receiving controller treats missing/empty `observed_*` keys as "leave alone, don't clobber." `Fusebox.HeartbeatPump` is the sole writer of `observed_version`/`observed_config_hash`, the host-charged cgroup/PSI facts (B-117), and — since B-190 — `disk_used_mb`/`disk_total_mb`. The in-VM sender is the sole writer of the guest-memory keys (B-052) and `migrations_pending` (B-103 — `:down` count from `Ecto.Migrator` across the app's running repos; absent key = unknown, never clobbers). The bare-metal `host_*_pct` keys are persisted by the controller as per-server `Metric` rows (`:cpu`/`:memory`/`:disk`), the path `DiskHigh` + the dashboards read (B-170, replacing the node_exporter → VictoriaMetrics pipeline).

> **`observed_config_hash`'s on-disk source must be written only by the apply path (B-175, 2026-06-23).** The pump derives `observed_config_hash` from `CONFIG_HASH=` in `/etc/firecracker/<slug>.env`. That is only a faithful *observed* signal if the file changes exactly when the running VM's config changes — i.e. at `apply_version`/`apply_config`, which restart the VM with freshly-built `env_content` (the actuator passes it to `DefaultAdapter.write_env/2`; §3.6 #1). `SyncIntent` used to *also* push the env file the instant `desired_config_hash` moved; the next pump tick then reported the new hash as observed while the VM still ran its boot-time env → false `:converged`, and the config never actually applied (blog server1/2 ran a stale 2-node `CLUSTER_NODES` for 27 h, 2026-06-12). That eager push is removed: the apply path is the **single writer** of the per-server env file (§4 invariant 1), so a bare config mutation can no longer flip the observed hash ahead of a restart. (`mix ops_center.control_plane.regen_env` remains an explicit operator override.)

> **Two classes of truth — do not blur them (B-117 / B-149 / B-190).** The two heartbeat sources report **different kinds** of fact, not the same fact from two angles:
> - **In-VM `HeartbeatSender` carries guest/app-only telemetry** — `cluster_peers`, `migrations_pending`, app `health`, and guest memory (`mem_*`; and, B-149, guest `MemAvailable` from `/proc/meminfo`). It is **NOT** the source of host-charged CPU/IO/memory-footprint, nor (since B-190) of disk. Guest memory is, however, the *authoritative VM memory-pressure utilization* signal: B-117 proved cgroup `anon` over-reports for Firecracker (the guest's own page cache is charged as host `anon`), so the host cannot substitute for it.
> - **`Fusebox.HeartbeatPump` carries host-charged cgroup v2 facts** (B-117) — CPU (`cgroup_cpu_usage_usec`), IO (`cgroup_io_*`), host memory footprint (`cgroup_mem_*`), the purpose-built pressure signal **PSI** (`psi_{cpu,mem,io}_some_avg10`) plus `cgroup_oom_kill` — **plus per-VM rootfs disk** (`disk_*`, B-190) and the host's own CPU/mem/disk (`host_*_pct`, B-170). PSI memory stall — not utilization from either side — is the correct "is this VM starved" signal (drives `VmMemoryPressure`, B-150).
>
> **Disk is not memory (B-190).** B-117's memory disanalogy is *fundamental* — a Firecracker guest's page cache is charged as host `anon`, so the host genuinely cannot see guest memory pressure. **Disk has no such trap:** on ZFS the rootfs is an instance zvol whose `logicalreferenced`/`volsize` is host-visible, so the pump reads per-VM rootfs fullness directly (one `zfs list` per tick) and `disk_*` **leaves the guest entirely**. (Use `logicalreferenced`, not `referenced`: the latter is *physical* post-compression bytes while `volsize` is *logical*, so the ratio would understate fullness by the compression factor — caught in prod 2026-06-13, blog at 3.74× read 18 % instead of ~38 %.) This reverses B-149's "disk is a guest fact" framing *for disk only* (memory's framing is unchanged). A VM not yet on a clone rootfs has no instance dataset, so it keeps its guest-reported `disk_*` until that project's rebuild flips it onto clone-rootfs + slim-the platform together (fleet-rebuild-2026 B-123) — a bounded dual-write transition (the two sources measure the same rootfs and roughly agree; last-writer-per-tick per replica is fine). **TRIM caveat:** without end-to-end discard the zvol `logicalreferenced` is a high-water-mark (over-reports, never under-reports — safe for an alert); enabling discard is a fleet-rebuild-2026 follow-up.
>
> Single-writer (§4 invariant 1) holds per field: the in-VM sender never writes `cgroup_*`/`psi_*`/`observed_*`/`disk_*`; the pump never writes `mem_*`/`migrations_pending`/`cluster_peers`. Field naming does not yet make the guest/host split self-evident (`mem_*` vs `cgroup_mem_*`); a clarifying `guest_*` rename is owed under B-149 and requires a dual-write window across the mixed-version fleet (B-123).

### 3.4 Reconciler → Actuator → Fusebox

```
Reconciler.evaluate({intent, replica, artifact, server_name})
  → %Decision{decision:
      :converged | :await_* | :paused | :no_intent
      | :apply_config
      # phased swap (one tick per phase, advances ReplicaState.swap_phase)
      | :swap_start_new          # phase 1 — start the new VM beside the old
      | :swap_health_check_new   # phase 2 — gate per Project.health_check_strategy (B-126)
      | :swap_wait_haproxy       # phase 3 — wait for HAProxyDeriver to flip routing
      | :swap_drain              # phase 4 — fixed cool-down so in-flight requests finish
      | :swap_reap_old           # phase 5 — stop the old VM
      | :swap_rollback           # health failed → reap the new VM, leave old serving
  }

if decision starts with :swap_* and mode == :authoritative:
  Actuator.<phase>(ctx)
    → :rpc.call(fusebox_node, Fusebox.ControlPlane, <primitive>, args, timeout)
    → :ok | {:error, reason}
  on :ok  → ReplicaState.swap_phase = <next>, last_swap_attempted_at = now
  on err  → ReplicaState.last_swap_error = reason, swap_phase unchanged
```

Each `:swap_*` decision corresponds to ONE primitive RPC. The reconciler advances the phase column on success; on failure it stays put and `/drift` shows `swap_phase` + `last_swap_error`. No phase ever depends on a previous phase's in-memory state — every step is recoverable from the database alone.

> **Amendment (B-126, swap health gate is strategy-aware, 2026-06-09):** Phase 2 (`:swap_health_check_new`) is no longer hard-wired to an HTTP `/health` probe. `Project.health_check_strategy` selects the gate: `:http` (default) runs the `health_check_vm` HTTP GET as before; `:heartbeat` passes only when the new replica self-reports `observed_version == target` + `health == :ok` + a fresh `last_heartbeat_at` (≤120 s), otherwise `{:error, :awaiting_heartbeat}` so the phase retries and rolls back after grace exactly as a failing HTTP probe would. This lets **HTTP-less projects converge through the phased swap** — notably `build_agent`, a pull-mode builder with no inbound listener, which previously could never pass phase 2 and so had to run paused. Safety is preserved: a dead VM never produces a fresh `:ok` self-report, so the gate still fails closed. The `health_check_vm` HTTP primitive (§2.8) and its 10 s timeout are unchanged for `:http` projects.

Timeouts (per primitive):

- `start_vm_for_version` — 90 s (image inject + VM boot + start_app)
- `health_check_vm` — 10 s (single HTTP GET)
- `stop_vm_for_version` — 30 s
- `apply_config` — 60 s (env regen + in-place restart)

RPC failures convert to `{:error, :timeout | {:rpc, reason}}`; never raise across the boundary.

### 3.4.1 Swap phase transitions

```
              ┌──────────────────────────────────┐
              ↓                                  │
  :idle ──→ desired != observed?               (operator sets new desired_version)
   ↑          ↓
   │     :swap_start_new ──ok──→ :swap_health_check_new
   │                              ↓
   │                          ok? ──no──→ :swap_rollback ──→ stop_vm(new) ──→ :idle
   │                              ↓ yes                          (alert; observed unchanged,
   │                          :swap_wait_haproxy                  old VM still serving)
   │                              ↓ (converge RPC ok AND be_<slug> UP at the NEW address — B-977)
   │                          :swap_drain  (10 s cool-down)
   │                              ↓
   │                          :swap_reap_old ──ok──→ :idle
   │                              │err
   │                              ↓
   └────── stays here, retried next tick ──────┘
```

Idempotency contract: invoking the same phase twice with the same args is a no-op. `start_vm_for_version` of an already-running VM at that hash returns `:ok`; `stop_vm_for_version` of a missing VM returns `:ok`.

**Gate-verification contract (B-977, 2026-08-07): `:swap_wait_haproxy` is judged by HAProxy truth, not by the callee's report of itself.** `swap_reap_old` is *built* to trust this gate — it stops the old VM the moment the gate goes green — so a gate that can pass without its work having landed is worse than no gate at all. `Actuators.Fusebox.swap_haproxy_converge/1` therefore returns `:ok` only when BOTH hold:

1. the `haproxy_converge` RPC to that server's fusebox returned `:ok` (anything else — `{:error, _}`, `{:badrpc, _}`, an undefined callee, a pre-flight refusal — is a gate failure, never an advance), **and**
2. the target host's **live HAProxy runtime** (`show servers state be_<slug>`, not the on-disk snippet) reports a server UP **at the new VM's address**, polled for up to `:swap_haproxy_verify_budget_ms` (15 s default — a `set server addr` resets the slot's check for ~rise×inter).

The address is the load-bearing half. On 2026-08-07 the converge RPC *did* run for ops_center/server5 and fusebox *did* answer `:ok` (`HAProxy service registered via Runtime API`), yet `be_ops_center/s5` stayed pointed at the outgoing VM — present, labelled, and UP the entire time. A label/state-only check (what [[B-359]]'s `haproxy_up_servers/1` returns) certifies that; only comparing the address catches it. `swap_reap_old` then stopped the address HAProxy was holding: 17 minutes of 50% 503s on `ops-center.example.com`, and — because fusebox posts telemetry through its own host's edge — a whole-host `recreate_app_dead` cascade ([[B-978]]).

An unreadable HAProxy is a gate **failure**, not a pass: "I could not look" and "I looked and it is serving" must not collapse to the same answer (§1.6). The phase stays `:swap_wait_haproxy`, the old VM keeps serving, `HAProxyStale` pages at 60 s, and the next tick retries the idempotent converge. Off-switch: `config :ops_center, :swap_haproxy_verify_mode, :observe` restores the pre-B-977 advance-on-RPC-`:ok` behaviour at runtime (default `:enforce`; anything that is not exactly `:observe` is `:enforce`, so a typo cannot silently disable the gate).

**Reap-verification contract (B-1057, 2026-08-11): `:swap_reap_old` is judged by kernel truth, not by the callee's report of itself.** The same rule as the gate above, one phase later and for the same reason: `swap_reap_old` closes the swap on `:ok`, so `:ok` must mean the old VM is *gone*, verified — not that the call returned.

`Fusebox.ControlPlane.stop_vm_for_version/3` therefore polls `/proc` (via the adapter's `vm_running?/1`, itself `KernelTruth.running?/1`) after the stop, up to `:verify_stopped_budget_ms` (5 s default — a firecracker process can outlive `systemctl stop` by a moment), and returns `{:error, {:still_running, vm}}` if the VM survives. The phase does not advance; the next tick retries the idempotent stop.

The failure this closes: `Fusebox.VM.Instance.lookup/1` is a *process registry* lookup, so `{:error, :not_found}` means "nothing is tracking this name", which both `DefaultAdapter.stop_vm/1` and this function mapped to `:ok`. On 2026-08-11 server4's registry had lost 7 of its 9 running VMs, and reaps aimed at them returned `:ok` having touched nothing — `example-app-28e541028927` ran 12 h and `other-app-1b9962ee92b7` 40 h past their swaps, on a host that then OOM-killed a example_app ingest VM. A cache saying "I have no record" and the kernel saying "no such process" are different facts and must not collapse (§1.4, §1.6). Detection of what leaks anyway is `StaleVersionVm` (B-1060), which reads the same kernel truth rather than `replica_states` — two VMs of one placement share one replica row, so the survivor's heartbeat hides the leak there.

Row-open contract (B-111, 2026-06-07): the `SwapAttempt` row is opened **at `:swap_start_new` dispatch time, before the actuator RPC** (`SwapBook.ensure_attempt_open/2`, called by both dispatch paths outside any transaction that wraps the dispatch, so the row cannot share fate with a dispatch that dies mid-transaction). A Fusebox `start_vm_for_version` error does NOT imply the VM didn't start (§1.4 — the kernel may disagree: RPC timeout, slow cold boot, fusebox restart mid-call). Pre-B-111 the row was created only on a *successful* dispatch, so an ambiguous-outcome dispatch let the new VM's heartbeat flip `observed_version` and the next tick declared `:converged` — a swap with no health gate, no haproxy gate, no drain, and no audit row (twice on 2026-06-07 during the B-103 rollout). With the row open first, a failed dispatch records its error on the row and the next tick re-enters the phased machinery: the idempotent retry picks a genuinely-running VM up at health-check, or genuinely retries the start. An attempt that never progresses is abandoned by the §5.1 #13 intent-stale path or surfaced by `ConvergenceStuck`.

Phase-target contract (post-B-012, 2026-05-25): the target_version on a swap is set once at `SwapAttempt.start` and never mutated. The §5.1 #10 "stale residual on swap_target_version" footgun is structurally impossible — a fresh swap means a fresh row. The "phase column wins over fresh drift" determinism property in §3.4 is preserved *within* a swap (the open SwapAttempt's phase drives decisions). Per §5.1 #13 the next iteration replaces this with "always converge to current intent, abandon stale swaps cleanly" — using `SwapAttempt.end_attempt(outcome: :abandoned)` as the abandonment primitive.

### 3.5 Cluster overlay

```
WireGuard: wg0, encrypted L3 tunnel between servers
  - serverN: 10.80.N.1/16 (server1 10.80.1.1, server2 10.80.2.1, …)
  - Carries Fusebox cluster (BEAM distribution), OpsCenter↔Fusebox RPC, and cross-server VM traffic
  - AllowedIPs include the remote fc-bridge subnet so cross-server VM reachability is transparent
  - systemd-networkd files at /etc/systemd/network/15-wg0.{netdev,network}

per-project VXLAN: br-<slug> + vx-<slug>, VNI = network_id, 10.10.<network_id>.0/24
  - Carries BEAM distribution between the project's per-server replicas
  - Same systemd-networkd file layout per project
  - HTTP/HAProxy traffic does NOT traverse per-project VXLANs (uses fc-bridge + WireGuard instead)
```

All declared by `infrastructure/playbooks/setup-cluster-networks.yml`. Reboots are self-healing. The mgmt VXLAN (`br-mgmt`/`vx-mgmt`, VNI 100, `10.10.100.0/24`) was retired on 2026-05-19; Fusebox cluster traffic now runs exclusively over WireGuard.

**Per-server addressing is data, not literals (B-171, 2026-06-12).** The whole scheme is a pure function of the `serverN` index — `OpsCenter.Topology` is the single source of truth (`serverN` → WG/Fusebox-mgmt `10.80.N.1`, fc-bridge/PgBouncer/syslog `172.20.N.1`, build_agent VM `.11`, ops_center VM `.12`, Fusebox node `fusebox@10.80.N.1`). No control-plane module may reintroduce a hardcoded `server1`/`server2` IP map — derive from `Topology` (or, for ops tooling, `FirecrackerManager`, which falls back to `Topology`). Registering a host = a `servers` row + adding its name to `FLEET_SERVERS` (drives `config/runtime.exs`); no code change.

### 3.6 Security events (added 2026-05-26)

```
Fusebox → OpsCenter:
  POST /api/internal/security/events
    [{source, severity, rule, message, host, timestamp, metadata}, ...]

  source ∈ {:falco, :process_scan, :network_scan, :fim, :ssh_auth, :config_drift}
  severity ∈ {:critical, :warning, :info}
  rule ∈ String.t()                    # e.g., "unexpected_process_on_host", "ssh_brute_force"
  message ∈ String.t()                 # Human-readable description
  host ∈ String.t()                    # e.g., "server1"
  timestamp ∈ DateTime.t()
  metadata ∈ map()                     # Falco output_fields, scan details, etc.
```

Auth: shared `INTERNAL_API_TOKEN` bearer (same as §3.2, §3.3).

**Writer attribution (manifest §4 invariant 1):**
- Falco (via eBPF) is the writer of real-time syscall events (`source: :falco`).
- `Fusebox.Security.PeriodicScanner` is the writer of periodic host state snapshots (`source ∈ {:process_scan, :network_scan, :fim, :ssh_auth, :config_drift}`).
- OpsCenter owns alert state derived from these events.
- No overlap between Falco and PeriodicScanner: Falco observes syscalls in real-time; PeriodicScanner observes `/proc` and files periodically. Both feed the same pipeline.

**Dispatch:**
- CRITICAL events: `SecurityEventHandler` calls `AlertManager.submit_findings/1` out-of-band (sub-second page delivery). Same pattern as `ReconcilerWatchdog`.
- WARNING/INFO events: recorded to `SliWindow` under `:host_security` SLI. Evaluated on the 1-minute `MonitoringTick`.
- All events: forwarded to `VictoriaLogs.LogShipper` with `_stream_fields: %{security: source}` for forensic retention.

**Alert rules (playbook §M2 extension, `docs/host-security-monitoring.md` §6):**

| # | Rule | Tier | Symptom |
|---|------|------|---------|
| S1 | `HostCriticalEvent` | Page | Falco CRITICAL event |
| S2 | `HostUnexpectedProcess` | Notify | Process outside whitelist |
| S3 | `HostUnexpectedOutbound` | Notify | Unexpected outbound connection |
| S4 | `HostFileIntegrityDrift` | Notify | Critical file changed |
| S5 | `HostConfigDrift` | Notify | Config diverges from declared |
| S6 | `SshBruteForce` | Notify → page | Rapid failed SSH auth |
| S7 | `HostNewListener` | Notify | Unexpected listening socket |
| S8 | `FalcoSilent` | Notify | No Falco events received |

### 3.7 Read-only project-DB query (added 2026-07-09, B-525)

```
MCP tool run_project_query {project, sql, params?, limit?}   # API-key → User actor; :db_query policy class; per-user db_query_group tag confines by mission group, overrides admin (B-531)
  → OpsCenter.Infrastructure.ProjectQuery.run/2
    → resolve Project by slug; assert agent_query_enabled     # else {:error, :not_enabled}, no connection
    → SQL guard: single statement ∈ {SELECT, WITH…SELECT, EXPLAIN}; clamp LIMIT   # early rejection only
    → Postgrex.start_link(hostname: Topology.pgbouncer_ip(server), port: 6432,
                          database: project.database_name, username: "#{slug}_ro", password: <Secret>)
    → transaction: SET TRANSACTION READ ONLY; SET LOCAL statement_timeout='5s'; query; ROLLBACK
    → cap rows + bytes → {:ok, %{columns, rows, row_count, truncated}}
    → write QueryAudit row
```

Enforcement layers (each independently sufficient for its job — see `docs/project-db-query.md` §1): (1) `<slug>_ro` role — SELECT-only, per-project table denylist, `default_transaction_read_only`, member of nothing; (2) read-only transaction + `statement_timeout`; (3) app-side `agent_query_enabled` allow-list, ops_center DB never enabled; (4) SQL guard; (5) API-key actor + `:db_query` policy + audit row — **a per-user `db_query_group` tag confines access by mission group and overrides admin** (B-531: a tagged caller may query only projects whose `mission_group` equals the tag, so a example_app-tagged key can never reach `other_app`'s DB and vice-versa; an untagged caller gets the default admin-or-member rule. Checked by `ProjectQuery.Checks.DbQueryAccess` against the `:project` argument, since the data-layer-less resource cannot use `relates_to_actor_via`). The tag confines *only* this tool, not other access. The `<slug>_ro` role has its own generated password, stored as an encrypted Secret and never equal to the app's `DB_PASSWORD` (B-4852; see `docs/project-db-query.md` §6).

### 3.8 Converger loop (added 2026-07-15, B-627)

```
Converger (periodic tick + PubSub on its declarative inputs) →
  observed = observe()               # LOWEST truth (§1.4): HAProxy `show servers state`, `zfs list`, /proc
  desired  = desired()               # from declarative state: ReplicaState.observed_ip, keep-policy, intent
  surface(divergence(observed, desired), on: "/drift")     # §1.6 — every tick, regardless of mode
  if diverged? and mode == :authoritative and not rate_limited?:
    converge(desired)                # IDEMPOTENT primitive: deriver re-assemble+reload, zfs destroy, stop_vm
    verify(re-observe())             # confirm it TOOK; on mismatch → retry/escalate, NEVER assume :ok
```

One Converger owns one divergence class; its converge primitive is idempotent (§4 invariant 2) and its observation is the lowest source of truth (§1.4). It NEVER fire-and-forgets: a re-derive/reload/prune whose RPC returns `:ok` is still verified against the *re-observed* state before the divergence is considered closed. Convergers are additive and shadow-first (each ships `:shadow` — logs the divergence + the intended converge — and graduates to `:authoritative` one class at a time, per §1.6 + the B-247 detect-before-act discipline).

### 3.9 MCP tool surface — contract for adding a tool (added 2026-07-29, B-806)

The `/mcp` endpoint exposes ~65 tools to agents that see only a **name and a description**. Both are part of the contract, and the failure they cause is silent: an agent that cannot find a tool does not error, it just does the wrong thing (B-799 — `comment_backlog` had no readable counterpart for months and nobody noticed, because nothing about the name suggested one was missing).

Rules for any NEW tool. Existing names are grandfathered: they are the public contract for collaborators' agents in other repos and are allow-listed by atom in `OpsCenter.Agent.Policy`, so **renaming is out of scope** — a rename is a coordinated multi-repo break for a readability gain.

1. **Naming.** `<verb>_<noun>` for actions (`create_backlog_item`, `recycle_vm`); `<noun>_<facet>` for state reads (`deployment_status`, `cluster_status`); plural for listings (`list_servers`). Do not invent a fourth shape.
2. **Every write names its read, and every read names its write.** A tool description must say how to observe what the tool did — `comment_backlog` → "read notes back with `backlog_activity`". A write-only surface is worse than no surface: people write into it believing they are heard (B-799), and an agent cannot tell the difference between "recorded" and "recorded and invisible".
3. **Listings are compact and self-describing.** No listing returns a record's long prose; return a projection plus `{returned, total, truncated, next_offset}` (`OpsCenter.Planning.SummaryPage`). AshAi caps an undeclared read at **25 rows** and returns a bare array, so a listing that does not carry its own total is silently truncated (B-801: 125 kB to show 6.7% of the queue).
4. **State the bounds in the description.** Default limit, default time window, and how to widen them. An unstated bound is discovered by being wrong (B-803: `active_builds` said "last 2h" while returning failures forever).
5. **Address records by the key humans use.** `B-NNN`, a slug, a server name — not a UUID. AshAi defaults an update tool's identity to the primary key; set `identity:` explicitly (B-804).
6. **Never make the caller derive a value the server owns.** Allocate it and return it (B-802: callers guessed the next ticket number from a listing that structurally could not show them the maximum).
7. **Record the call.** Every tool call writes an `McpToolCall` row via `OpsCenterWeb.Plugs.RecordMcpToolCall` — argument *keys* only, never values (B-800). Check `mcp_tool_usage` before claiming anything about how a tool is used; every ergonomics claim made without it has been an anecdote.

One trap worth knowing before it costs an afternoon: **AshAi's serializer emits public *attributes* plus whatever the tool's `load:` names, and silently drops everything else.** A public aggregate, calculation or relationship that the tool does not `load:` is absent from the payload with no error, and `timestamps()` is private by default — which is exactly how B-799's comment rows stayed invisible while being written correctly for months. Assert on the decoded wire payload of a real `POST /mcp` (see `test/ops_center_web/mcp_backlog_e2e_test.exs`), never on the tool's `load:` config.

---

## 4. Invariants

These are properties the system guarantees at all times. Any change that violates one of them is a regression.

1. **Single source of truth per field.** Every column in `ReplicaState`, `ProjectIntent`, `BuildArtifact` has exactly one writer. Field-by-field ownership is documented in the resource definition. The 2026-05-03 firework happened in three places where this was violated implicitly: `swap_target_version` was written by the actuator, the reconciler advance, AND the manual residual-clear path with no documented contract; fixed by §5.1 #10. Future additions: the writer goes in the attribute's `description`, code review enforces.
2. **Idempotent primitives.** `apply_version`, `apply_config`, `register_artifact`, `distribute_artifact`, `register_service`, queue-row state transitions, and heartbeats can all be invoked twice with identical arguments and produce identical results.
3. **No mutable refs.** No symlinks named `-current`, no "latest" tags, no `Project.current_version` reads outside backwards-compat shims. All references are content-addressed.
4. **No half-success.** A subsystem either succeeds atomically and reports it, or fails and the state remains as before. Reconciler will not see "version partly applied."
5. **Reboot-safe hosts.** Every infrastructure resource needed for the cluster overlay, firewall, and host services is declared on disk and recreated automatically on boot. Build agent VM auto-starts via `Fusebox.Autostart`; its sidecar build cache volume (the §1.3 carve-out) is declared in Ansible. Cold-start without prior state requires the build_agent bootstrap task (§2.2, runbook).
6. **Audit-traceable decisions.** Every reconciler decision, every actuator outcome, every queue claim, every artifact status change is persisted with timestamp and reason. Operators can reconstruct any past convergence path **within the retention window**. (Amended 2026-06-07, B-107: persistence is bounded, not eternal — `reconciler_decisions` is retained 14 days, terminal alerts 90 days, pruned daily by `OpsCenter.Jobs.PruneReconcilerDecisions`. Unbounded audit growth reached 1.1M rows / 526 MB and taxed the Patroni leader's CPU on every hot read — an audit trail that degrades the control plane it audits is self-defeating. Incident forensics has never needed more than a few days; anything that must outlive the window belongs in `docs/incidents/`.)
7. **Operator override.** Any project can be paused (reconciler stops acting, drift remains visible) at any time. Any project can be rolled back by setting `desired_version` to a previous hash.
8. **Self-reporting cluster overlay.** Fusebox-peer reachability is probed every 30 s and surfaced on `/drift`. A torn-down VXLAN cannot hide.

---

## 5. Future development

Work that fits inside the manifest. Anything outside the manifest is a redesign and needs an amendment.

### 5.1 Owed work

Owed work against this manifest is tracked as backlog tickets in your
OpsCenter instance, not in this document. When a ticket changes a contract
above, amend the manifest in the same change (see §6).

### 5.2 Latent capabilities the manifest unlocks

These are *not* committed work. They are things the architecture admits cheaply once §5.1 is done.

- **Multi-region.** Adding a third server is one `replica_servers` entry, one `setup-cluster-networks.yml` run, and one DNS row. The reconciler does not need to know.
- **Multi-tenant builds.** A second build VM (or a build agent on a developer laptop) can claim queue rows safely; per-project serialization is server-side.
- **Canary / staged rollouts.** A `ProjectIntent.replica_groups` field could split servers into ordered tiers; the reconciler converges tier 1 before tier 2. The data model is ready; the evaluator needs the new branch.
- **Time-travel.** `ReconcilerDecision` rows already capture the convergence path. A "what was running at T?" query is a join, not a feature.
- **Project lifecycle ops.** Renaming a project, archiving an old one, transferring ownership all reduce to writing facts.
- **External actuators.** The `Reconciler.Actuator` behaviour is one module away from talking to non-Fusebox targets (a managed K8s, a bare cloud VM, a third-party PaaS). The reconciler does not care.
- **Disaster recovery.** Because state is the database + content-addressed files, a clean rebuild of either bare-metal host is `setup-cluster-networks.yml` + restore artifacts from peer + start `fusebox.service`. No imperative deploy log to replay.

### 5.3 What is explicitly out of scope

These have been considered and deliberately excluded. A future revision can revisit them, but each requires a manifest update, not just a PR.

- **Kubernetes adoption.** We adopt the K8s control-loop *discipline* without the runtime complexity. If the load grows past what two BEAM nodes can manage, that is the threshold to revisit.
- **Per-VM agents that mutate config.** The in-VM heartbeat sender contributes signals; it does not run Ansible inside the VM, edit its own env, or change HAProxy. Those belong on the host.
- **Eventual consistency that can mask drift.** Every divergence between desired and observed must be visible on `/drift` within one reconciler tick. We do not build "self-correcting in 6 hours" features.
- **~~Manual deploys to recover.~~** Sharpened (post-2026-05-03, refined 2026-05-19): the original "SSH and patch reality is not a recovery procedure" stands for *patching reality outside the reconciler's view*. **Two operator-driven primitive paths are first-class** and explicitly endorsed:
    1. **`/drift` per-row primitive dispatch** (§5.1 #15) — admin-only, audited, calls the same idempotent actuator the reconciler uses. For day-to-day "the control loop is stuck, push it forward."
    2. **`mix opscenter.build_agent.bootstrap`** (§2.2) — the out-of-band path that exists *because* the build pipeline is also a project that needs deploying. Used at initial provisioning and after catastrophic loss of all build_agent state. The same idempotency-via-registered-artifact contract holds; the only difference is that the cross-compile happens off-cluster.

    The 2026-05-03 incident proved human intervention is inevitable when the control loop itself is sick; the 2026-05-19 incident proved human intervention is inevitable when the *build path* itself is unavailable. A reliable system makes the inevitable safe, not impossible. The reconciler is still the bug if it couldn't have self-healed once a working build_agent exists; the escape hatches are how we keep operating while we fix it.

---

## 6. Amending this manifest

Manifest changes are pull requests against `docs/manifest.md` with the following:

1. **What is changing and why.** Reference the failure mode, opportunity, or scaling pressure that motivates the change.
2. **Which invariant or contract is affected.** Be specific. If the change touches §3 (interaction contracts) or §4 (invariants), call it out in the PR title.
3. **Migration path.** A change that breaks an existing component requires a deprecation window or feature flag.
4. **Update to dependent docs.** `CLAUDE.md`, runbooks, and any developer-facing docs that reference the old contract.

The manifest is the contract. Code that contradicts it is a bug — in the code, or in the manifest. We pick which one to fix consciously, in writing.
