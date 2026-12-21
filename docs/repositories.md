# Repository Architecture

The OpsCenter platform spans **five core repositories plus a forkable management template** and **N tenant projects** (one repo each), all public since v1.1.0 (2026-12-18). This document maps each repo and what it owns. (The pre-v1 private layout — `ops_center` / `build_agent` / `fusebox` / `ops_center_runtime` — is historical; see Historical / superseded repos for the name mapping.)

If you're new to the platform, read this *before* opening any individual repo. The boundaries between repos are stable; the implementations inside aren't always.

---

## At a glance

```
                                   ┌──────────────────────┐
                                   │   github.com/        │
                                   │   kittyfromouterspace │
                                   └──────────┬───────────┘
                                              │
             ┌──────────────────┬─────────┴────────┬──────────────────┐
             │                  │                  │                  │
        ops-center        ops-center-builder  ops-center-host   opscenter-runtime
        (control plane)   (build agent)       (host agent)      (integration libs:
             │                  │                  │             Elixir/PHP/Python)
             │                  └──────────────────┤                  │
             ▼                                     ▼                  ▼
        (deployed via                        (deployed on    (linked by every
        its own pipeline)                     every compute    tenant app +
                                              host)            the control plane)
                                                               │
                                                        ┌──────┴──────┐
                                                        │ tenant apps │
                                                        │ (any stack) │
                                                        └─────────────┘
                                                   ops-center-ui + ops-center-mgmt
                                                   (shared LiveView UI; per-org template)
```

---

## Core platform

These repos compose the platform. Each has a single, narrow responsibility (manifest §2). Their boundaries are stable; we change them by amending the manifest, not by reshuffling code.

### `ops-center`

| Attribute | Value |
|---|---|
| **Repository** | `github.com/kittyfromouterspace/ops-center` |
| **Stack** | Elixir 1.20 / OTP 29 · Phoenix 1.8 · LiveView 1.1 · Ash 3.x · PostgreSQL 16 |
| **Role** | Orchestrator. Owns desired state. Drives reconciliation. Hosts the operator UI. |
| **Deploy target** | Two Firecracker VMs at `172.20.{1,2}.12` (watchdog-managed static placement). |
| **Status** | v1.1.0 (2026-12-18). The manifest contract lives here (`docs/manifest.md`); the backlog lives in the ops-center planning store (MCP), not in files. |

**What it owns:**
- Webhooks (`POST /api/webhooks/github`) → write `ProjectIntent.desired_source_ref` + `BuildQueue` rows.
- Reconciler (`OpsCenter.ControlPlane.Reconciler.{evaluate,Loop,Decision}`) — the two parallel loops.
- Actuator (`OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox`) — bridges decisions to Fusebox RPCs.
- Operator UI: `/drift`, `/monitoring`, `/slo-attainment`, `/incidents`, per-project pages.
- Alert pipeline: `OpsCenter.Monitoring.*` (rules, leader-elected AlertManager, SliWindow, runbook-coupled dispatch).
- All Ash domain resources: `Project`, `ProjectIntent`, `BuildArtifact`, `ReplicaState`, `ReconcilerDecision`, `Secret`, `ContainerBinding`, `Alert`, `Incident`, `MaintenanceWindow`, etc.
- The Ansible inventory at `infrastructure/`.

**Does not:** compile code, mutate VMs directly, write HAProxy config, or hold persistent in-memory state across reboots. Every fact lives in the DB.

**Key directories:**
- `lib/ops_center/domain/` — Ash domain resources (`Project`, `Server`, `Secret`, …)
- `lib/ops_center/control_plane/` — reconciler + actuator + EnvBuilder + ConfigHash + SyncIntent
- `lib/ops_center/infrastructure/` — service clients (Fusebox RPC, SSH, GitHub, Build Agent)
- `lib/ops_center/monitoring/` — alert rules + supervisor + leader election + SLI windows
- `lib/ops_center_web/live/` — LiveViews (operator UI)
- `infrastructure/roles/` — Ansible roles (includes meilisearch, nftables, haproxy, mariadb, redis)
- `infrastructure/playbooks/` — playbooks (site bring-up, rebuild, offboarding)
- `infrastructure/runbooks/` — operator procedures (reference-install hostnames appear as examples)
- `docs/` — `manifest.md`, `playbook/`, `architecture.md`/`profiles.md`/`ticketing.md` (incident reviews and per-org records live in the operator's mgmt fork, not shipped)

**Branch**: `main` · **Release**: `v1.1.0` tag
**Dependency boundary**: depends on `ops_center_runtime` + `ops_center_ui` by Git tag from their public repos (see Cross-repo dependencies).

---

### `ops-center-builder`

| Attribute | Value |
|---|---|
| **Repository** | `github.com/kittyfromouterspace/ops-center-builder` |
| **Stack** | Elixir 1.20 / OTP 29 (musl Alpine) · standalone OTP release |
| **Role** | Compiler. Claims build queue rows, fetches source, runs the per-stack pipeline (Mix release for Elixir stacks; framework profiles for Laravel/PHP/Next.js/Flask/static — see ops-center `docs/profiles.md`), produces content-addressed artifacts, registers them with OpsCenter. |
| **Deploy target** | Persistent build VM at `.11` on a compute host's fc-bridge. Rootfs + cache sidecar split. |
| **Status** | v1.1.0 (2026-12-18). |

**What it owns:**
- `BuildAgent.QueuePoller` — polls `POST /api/internal/build-queue/claim` every 5s.
- `BuildAgent.BuildPipeline` — clone, deps fetch, compile, package: Mix release for Elixir stacks, `BuildAgent.Profiles.*` pipelines for the other stacks.
- `BuildAgent.OpsCenterClient` — `register`, `mark_status`, `mark_present_on`, `mark_build_done` (all retry to terminal failure).
- Image-baking via Podman (the Ansible-managed rootfs rebuild).
- After tarball is ready, hands off to `Fusebox.DeployOrchestrator.deploy/2` via RPC.

**Does not:** decide what to deploy, push to a host directly, touch HAProxy, register itself with OpsCenter at boot.

**Lifecycle quirk**: the builder IS a project — but it's also the *one project* whose compiler is itself. The bootstrap cold-start case (no builder exists yet) is deferred; for every realistic recovery, the `playbooks/rebuild-build-vm.yml` flow handles it.

**Branch**: `main` · **Release**: `v1.1.0` tag

**Dependency boundary**: depends on `ops_center_runtime` by Git tag. `Secrets.bootstrap!()` runs at the top of `runtime.exs`, so the builder pulls its sealed secret bundle from OpsCenter at VM boot and applies the FUSEBOX distribution cookie via `:erlang.set_cookie/1` pre-cluster (off-disk) — its env comes from the standard `Secret`/`ContainerBinding` surface, not an Ansible env file.

---

### `ops-center-host`

| Attribute | Value |
|---|---|
| **Repository** | `github.com/kittyfromouterspace/ops-center-host` |
| **Stack** | Elixir 1.20 / OTP 29 (musl on bare metal) · BEAM cluster across servers |
| **Role** | Host daemon. Owns Firecracker VM lifecycle, image assembly, artifact placement, HAProxy config, kernel-truth reading. CLI wrapper: `fusebox-ctl`. |
| **Deploy target** | Bare metal on every compute host (`/opt/fusebox/` + `fusebox.service`). |
| **Status** | v1.1.0 (2026-12-18). |

**What it owns:**
- `Fusebox.ControlPlane` — the API the actuator calls (`start_vm_for_version`, `health_check_vm`, `stop_vm_for_version`, `apply_config`, `register_artifact`, `distribute_artifact`).
- `Fusebox.HAProxy` — writes `/etc/haproxy/services.d/<project>-*.cfg`, reloads HAProxy.
- `Fusebox.HeartbeatPump` — reads `/proc/*/cmdline` for actual `firecracker --id <name>` processes (kernel truth, manifest §1.4 sharpening), POSTs to `/api/internal/heartbeat`.
- `Fusebox.OpsCenterWatchdog` — restarts ops_center VMs from `/etc/firecracker/ops_center.env` when they disappear from kernel truth.
- `Fusebox.Autostart` — re-adopts running VMs from `recovery.json` on fusebox restart.
- `Fusebox.Env` — single writer of `/etc/firecracker/<slug>.env`.

**Does not:** read OpsCenter resources, decide whether to act, sequence the swap, or maintain its own desired-state store. It's a library of host primitives, not a controller.

**Branch**: `main` · **Release**: `v1.1.0` tag

**Dependency boundary**: depends on `opscenter-runtime` (Elixir lib) by Git tag. Does not depend on ops-center or ops-center-builder code. Talks to ops-center via HTTP heartbeats + the `Fusebox.ControlPlane` RPC API over Erlang distribution.

---

### `opscenter-runtime`

| Attribute | Value |
|---|---|
| **Repository** | `github.com/kittyfromouterspace/opscenter-runtime` |
| **Stack** | Elixir library (Mix) + PHP package (Composer) + Python package (pip/uv), versioned together |
| **Role** | Integration libraries used by tenant apps + ops-center itself. Provide sealed-secret bundle bootstrap, heartbeat, health, metrics and drain signalling with identical wire contracts per ecosystem. |
| **Deploy target** | Consumed as deps: `{:ops_center_runtime, github: "kittyfromouterspace/opscenter-runtime", tag: "v1.1.0"}`, `ops-center/runtime` from the split repository `kittyfromouterspace/opscenter-runtime-php` (Composer `vcs` repository; see profiles.md), `pip install opscenter-runtime`. |
| **Status** | v1.1.0 (2026-12-18). The Elixir lib also carries the shared quality-gate runner + canonical steps every repo shells out to. |

**What it owns:**
- `OpsCenter.Runtime.Secrets` — boot-time bundle fetch from OpsCenter; plaintext stays in BEAM `:persistent_term`, never disk ([Playbook S1](playbook/02-security.md)).
- `OpsCenter.Runtime.HeartbeatSender` — in-VM POSTer of `health` + `cluster_peers` (transitive child of every project's supervision tree since 0.4.0).
- `OpsCenter.Runtime.Cluster.Connector` — reads `CLUSTER_NODES` env, retries `Node.connect` every 5s. Replaces libcluster for OpsCenter apps.
- `OpsCenter.Runtime.HealthPlug` — `/health` endpoint (liveness only, DB-free).
- Hot-upgrade primitives (Elixir stacks with `deploy_strategy: :hot_upgrade`).
- PHP package (`packages/php`): transport-injectable core + Laravel provider (`opscenter:heartbeat`/`opscenter:metrics` commands, `/health`, migration/drain probes).
- Python package (`packages/python`): framework-agnostic core + Flask extension (health blueprint, drain tracking, single-worker-thread election).

**Branch**: `main` · **Release**: `v1.1.0` tag

**Dependency boundary**: standalone libraries. Every consumer pins the Git tag in its lockfile (see Cross-repo dependencies).

---

### `ops-center-ui`

| **Repository** | `github.com/kittyfromouterspace/ops-center-ui` |
| **Stack** | Elixir library (Phoenix LiveView components, Tailwind design tokens) |
| **Role** | Shared UI primitives consumed by ops-center and tenant Elixir apps. Domain-neutral: data fetching, routes, events and business logic stay in the consuming application. |
| **Status** | v1.1.0 (2026-12-18). |

**Dependency boundary**: standalone library; consumers pin by Git tag (`v1.1.0`).

---

### `ops-center-mgmt`

| **Repository** | `github.com/kittyfromouterspace/ops-center-mgmt` (template) |
| **Stack** | Docs/config template (no code) |
| **Role** | Forkable per-organisation layer: agent skills/context, runbook templates, workspace config, and the Ansible inventory/group_vars carrying your real domains, hosts and secrets. Everything org-specific lives in your fork, never upstream. |
| **Status** | v1.1.0 template (2026-12-17). |

---

## Tenant projects

Each tenant project is its own repo, its own deploy key, and its own database. Tenants are framework apps — any stack in [docs/profiles.md](profiles.md) (Phoenix/OTP, Laravel, plain PHP, Next.js, Flask, static) — that link the runtime library for their ecosystem (Elixir/PHP/Python `opscenter-runtime`), honour the guest contract (`bin/<slug> daemon|stop`, `bin/migrate`, `/health`), are built by ops-center-builder, run by ops-center-host, and are observed by ops-center.

The contract for tenant projects lives in [Playbook 07-adding-projects.md](playbook/07-adding-projects.md). Onboarding a new project = applying that contract. Reference-install tenants are not shipped in this public snapshot; `mix setup` seeds one demo project.

### `ops-center` (yes, itself)

OpsCenter is also a tenant project — it deploys via its own pipeline. The watchdog-managed static placement at `172.20.{1,2}.12` is the one tenant-shape carve-out.

---

## Repository status snapshot

As of v1.1.1 (2026-12-20). Repos without changes keep their v1.1.0 tag:

| Repo | Branch | Release | Lifecycle |
|---|---|---|---|
| ops-center | main | `v1.1.1` | **active** |
| ops-center-builder | main | `v1.1.1` | **active** |
| ops-center-host | main | `v1.1.1` | **active** |
| opscenter-runtime | main | `v1.1.0` | **active** |
| ops-center-ui | main | `v1.1.0` | **active** |
| ops-center-mgmt | main | `v1.1.0` (template) | **active** (fork per organisation) |

All six repos are public, on `main`, Apache-2.0, with quality gates attested on the release commits. Tenant app repos live outside this set (one per organisation project).

---

## Cross-repo dependencies

```
                     ┌───────────────────────┐
                     │ opscenter-runtime     │
                     │ (Elixir · PHP · Python)│
                     └───────────┬───────────┘
                                 │
         ┌───────────┬───────────┴──────────┬───────────────┐
         │           │                      │               │
         ▼           ▼                      ▼               ▼
   ops-center  ops-center-builder    tenant apps     (every app's
   (via lock)  (via lock)            (via lock)       supervision tree /
                                                     artisan / Flask ext)
         │
         │ depends on the ops-center-host RPC contract (not source)
         ▼
   ops-center-host (separate BEAM cluster per host)
```

**Pinning rule**: Elixir consumers pin `ops_center_runtime`/`ops_center_ui` by Git tag (`v1.1.0`) in `mix.lock`; PHP tenants require `ops-center/runtime` via Composer; Python tenants install `opscenter-runtime` via pip/uv. Bumping a shared lib means tagging its release, then a coordinated bump across consumers in a single window.

**OpsCenter ↔ ops-center-host**: BEAM distribution over WireGuard `wg0` (cookie set via `Fusebox.Env`). The wire protocol is the `Fusebox.ControlPlane` module's public API.

**OpsCenter ↔ ops-center-builder**: HTTP only (`/api/internal/*`). The builder has no BEAM connection to OpsCenter; the claim/register HTTP contract is the boundary.

**Tenant project ↔ OpsCenter**: HTTP heartbeats (in-VM `OpsCenter.Runtime.HeartbeatSender`), boot-token bundle fetch (`OpsCenter.Runtime.Secrets`), no direct BEAM connection.

---

## Where each contract lives

| Contract | Repo | File |
|---|---|---|
| Manifest (control-plane contract) | ops-center | `docs/manifest.md` |
| Playbook (agent rules) | ops-center | `docs/playbook/*.md` |
| Incident reviews | operator's mgmt fork | not shipped in this repo |
| Backlog (owed work) | ops-center planning store | MCP tools (never files in this repo) |
| Build queue + artifact API | ops-center | `lib/ops_center_web/controllers/api/internal_controller.ex` |
| Fusebox RPC API | ops-center-host | `lib/fusebox/control_plane.ex` |
| HAProxy template | ops-center-host | `lib/fusebox/haproxy.ex` |
| opscenter-runtime APIs | opscenter-runtime | Elixir: `lib/ops_center_runtime.ex` (+ submodules); PHP: `packages/php`; Python: `packages/python` |
| Build pipeline contract | ops-center-builder | `lib/build_agent/build_pipeline.ex` |

If you change a contract in one repo, the consumer repos need a coordinated bump. The [extending-infrastructure playbook](playbook/06-extending-infrastructure.md) covers this for the OpsCenter → Ansible direction; for Elixir cross-repo changes, the procedure is:

1. Change the producer repo.
2. Tag / push.
3. Bump every consumer's `mix.lock`.
4. Deploy consumers in a deliberate order (usually leaf-first: tenant apps → ops-center → ops-center-host last).

---

## When to add a new repo

A new repo is justified when:

1. It's a **new tenant project** — follow [Playbook 07](playbook/07-adding-projects.md).
2. It's **shared code used by multiple apps** — extend `opscenter-runtime` first; only split if the shared concern is genuinely orthogonal.
3. It's a **new platform component** with a distinct role from the existing core set. This requires a manifest amendment first (manifest §6).

A new repo is NOT justified for:

- A subsystem of an existing repo (use a directory + namespace).
- A one-off script (use `infrastructure/scripts/` in ops-center).
- A documentation drop (use `docs/`).
- A hypothetical future feature ("we'll need this eventually" — wait until concrete).

The core repo set is deliberate. Each one's boundary is documented in manifest §2; each one's role fits in one paragraph. If a new repo's role doesn't, the design isn't ready.

---

## Maintenance

This document is updated when:
- A repo enters or leaves the production fleet (new tenant, decommission).
- A repo's role materially changes (rare — that's a manifest amendment).
- A repo's lifecycle status changes (stale → archived, etc.).

Updates are merged alongside the change that motivates them, not as a separate "doc pass."
