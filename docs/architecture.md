# OpsCenter Architecture

OpsCenter is a self-hosted infrastructure management platform built with Elixir, Phoenix LiveView, and the Ash Framework. It manages Firecracker micro-VMs across a small fleet of bare-metal hosts (two fusebox-backed compute hosts plus a voter), handling automated deployments, secret management, monitoring, alerting, and database operations.

## System Overview

See `docs/infrastructure.md` for the fleet layout (host types, addressing, host services); example fleet below uses the `serverN` convention (`server1`/`server2` compute, `server3` voter).

```
                        ┌─────────────────────────────────┐
                        │           Cloudflare             │
                        │   DNS round-robin to both IPs    │
                        └──────────┬──────────┬───────────┘
                                   │          │
                    ┌──────────────▼──┐  ┌────▼──────────────┐
                    │    Server 1      │  │    Server 2        │
                    │  203.0.113.11    │  │  203.0.113.12     │
                    │  WG: 10.80.1.1  │  │  WG: 10.80.2.1   │
                    └──────┬──────────┘  └────┬──────────────┘
                           │   WireGuard VPN   │
                           └───────┬───────────┘
                                   │
           ┌───────────────────────┼──────────────────────────┐
           │            Host Services (bare metal)             │
           │  HAProxy (80/443)  │  Fusebox (BEAM)              │
           │  PostgreSQL (5432) │  PgBouncer (6432)            │
           │  VictoriaLogs (9428) │  WireGuard (51820)         │
           │  Patroni (5010 Raft) │  EPMD (4369)               │
           └───────────────────────┼──────────────────────────┘
                                   │
           ┌───────────────────────┼──────────────────────────┐
           │         Firecracker Bridge (172.20.{1,2}.0/24) │
           │                                                    │
           │  Build VM (.11) — persistent rootfs    │
           │  OpsCenter VM (.12)                    │
           │  app VMs (dynamic .20+)                       │
           │         │
           └───────────────────────┼──────────────────────────┘
                                   │
           ┌───────────────────────┼──────────────────────────┐
           │    Per-Project VXLAN Overlay (over WireGuard)      │
           │  ops_center:    10.10.1.0/24  (network_id=1)      │
           │  <project>:     10.10.{network_id}.0/24      │
           │       │
           └────────────────────────────────────────────────────┘
```

## Technology Stack

| Layer | Technology |
|-------|-----------|
| Language | Elixir 1.19.5 / Erlang OTP 28 |
| Web Framework | Phoenix 1.8.4 / LiveView 1.1.25 |
| Domain Framework | Ash 3.x (resources, actions, policies, PubSub) |
| Database | PostgreSQL 16 via Patroni HA + PgBouncer |
| Job Queue | Oban (cron-scheduled + on-demand workers) |
| Encryption | Cloak (AES-256-GCM) |
| Authentication | AshAuthentication (password, magic link, TOTP 2FA) |
| Email | Swoosh + Postmark |
| HTTP Client | Req |
| Asset Pipeline | esbuild + Tailwind CSS + DaisyUI |
| UI Theme | Cyberdeck / CRT aesthetic |
| VM Runtime | Firecracker micro-VMs |
| Service Discovery | HAProxy service configs (via Fusebox) |
| Reverse Proxy | HAProxy (Let's Encrypt) |
| Log Aggregation | VictoriaLogs |
| Networking | WireGuard mesh + VXLAN overlays |
| Config Management | Ansible |
| Version Management | asdf (.tool-versions) |

## Application Structure

```
ops_center/
├── lib/
│   ├── ops_center/
│   │   ├── application.ex          # OTP supervision tree
│   │   ├── domain.ex               # Ash domain (16 resources)
│   │   ├── accounts.ex             # Auth domain (User, Token, BackupCode, AuthEvent)
│   │   ├── domain/                 # All Ash resources
│   │   ├── infrastructure/         # External service clients
│   │   ├── jobs/                   # Oban workers + GenServers
│   │   ├── notifications/          # Alert email system
│   │   ├── victoria_logs/          # Log shipping
│   │   ├── vault.ex                # Cloak encryption
│   │   ├── cluster_connector.ex    # Erlang node clustering
│   │   └── pub_sub/                # PubSub broadcaster
│   └── ops_center_web/
│       ├── router.ex               # All routes and pipelines
│       ├── live/                    # 21 LiveView modules
│       ├── controllers/            # REST + webhook controllers
│       ├── components/             # UI components (ops_components, core_components)
│       ├── plugs/                  # Security headers, rate limiting, auth
│       └── live_user_auth.ex       # LiveView auth hooks
├── build_agent/                    # Separate OTP app for builds
├── infrastructure/                 # Ansible playbooks, roles, runbooks
├── config/                         # Phoenix configuration
├── priv/repo/migrations/           # 20 Ecto migrations
└── assets/                         # JS/CSS frontend
```

## Supervision Tree

The OTP application starts these children in order:

1. **Telemetry** — Metrics collection (Phoenix telemetry)
2. **Repo** — Ecto PostgreSQL connection pool; **ReplicaRepo** (read-only, the read replica) follows only when `REPLICA_DATABASE_URL` is set (B-5196)
3. **Vault** — Cloak encryption vault (AES-256-GCM)
4. **RateLimiter** — Hammer-based rate limiting (5-min cleanup)
5. **DNSCluster** — Optional DNS-based Erlang clustering
6. **ClusterConnector** — Explicit Erlang node connections (CLUSTER_NODES env)
7. **Oban** — Job queue with cron scheduler
8. **PubSub** — Phoenix PubSub for real-time updates
9. **LogShipper** — VictoriaLogs log forwarding
10. **Endpoint** — Phoenix HTTP server (Bandit adapter)
11. **AshAuthentication.Supervisor** — Auth token management
12. **DeploymentReconciler** — Reconciles orphaned deployments on startup

## Ash Domains

### OpsCenter.Domain (16 resources)

**Infrastructure:**

- `Server` — Physical hosts (upserted from Fusebox node list)
- `Vm` — Firecracker VMs (upserted from Fusebox)
- `Database` — PostgreSQL databases (upserted from pg_stat)
- `HealthCheck` — Service health status (upserted from health check probes)
- `Metric` — Time-series metrics (CPU, memory, disk, network)

**Deployment:**

- `Project` — Managed applications with repo, domain, VM config
- `Deployment` — Deploy records with status tracking and logs
- `Release` — Built release artifacts
- `BuildJob` — Build queue entries

**Secrets:**

- `Secret` — Encrypted key-value store (Cloak AES-256-GCM)
- `ContainerBinding` — Maps secrets → project env vars

**Monitoring:**

- `Alert` — Active/resolved alerts with severity and failure counts
- `AlertNotification` — Email notification audit trail
- `Backup` — Database backup records (pg_dump + Tarsnap)
- `MaintenanceWindow` — Scheduled maintenance periods

**Access:**

- `ProjectMembership` — User-project role assignments

### OpsCenter.Accounts (4 resources)

- `User` — Platform users (email, password, status, platform_role, TOTP)
- `Token` — AshAuthentication session/confirmation tokens
- `BackupCode` — TOTP recovery codes (hashed)
- `AuthEvent` — Login/logout/failure audit log

## Background Jobs

| Worker | Schedule | Purpose |
|--------|----------|---------|
| HealthChecker | Every 1 min | Run HTTP health checks against all services |
| MonitoringTick | Every 1 min | Evaluate symptom-based alert rules (§2 proposal) |
| ContainerSynchronizer | Every 1 min | Sync Fusebox VM state → VM records |
| DatabaseMonitor | Every 1 min | Monitor PostgreSQL replication and sizes |
| DatabaseBackup | 2:30 AM daily | Trigger and track database backups |
| TrafficRollup | Every 5 min (:01, :06, …) | HAProxy access log → per-project traffic rollups (`OpsCenter.Traffic`, B-3239) |
| TrafficMaintenance | Hourly at :07 | Fold 5-min → hourly → daily traffic, create/drop partitions, prune visitor ids (B-3237) |
| ProvisionWorker | On-demand | Provision new projects (GitHub + Ansible) |
| EnvRegenWorker | On-demand | Regenerate env files when secrets change |
| DeploymentReconciler | Startup | Reconcile orphaned deployments |

Oban uses leader election so each cron job runs on only one cluster node.

## Private App Metrics (B-3251..B-3253)

Every app reports metrics by **pushing**, never by serving an endpoint:
`OpsCenter.Runtime.MetricsPusher` runs the built-in BEAM collector plus the app's own
collectors (`config :ops_center_runtime, :metrics_collectors`) every 60 s and POSTs
them to `/api/internal/metrics` with the project's `HEARTBEAT_TOKEN`.
`MetricsIngestController` accepts only a runtime **capability grant** (B-1452) —
the shared fleet bearer gets `403 grant_required` — and stores under the
grant's identity, ignoring anything the payload claims. Both ends validate with
the same `OpsCenter.Runtime.Metrics.validate_payload/1`. Storage is `app_metrics`
(partitioned by day); the only reader is the mission page's METRICS tab.
`OpsCenter.Runtime.MetricsPlug` is private by default and removed from endpoints.

## Real-Time Updates

Phoenix PubSub topics drive LiveView updates:

| Topic | Events | Consumers |
|-------|--------|-----------|
| `:metrics` | Server/VM metric updates | DashboardLive, ServerLive |
| `:health` | Health check changes | DashboardLive |
| `:deployments` | Status changes, log output | DeploymentLive, DeploymentsLive, DashboardLive |
| `:vms` | VM state changes | VmsLive, VmLive |
| `:alerts` | Alert trigger/clear | MissionControlLive, DashboardLive, LogAnalysisLive |
| `:backups` | Backup completion | BackupsLive |

## Multi-Server Architecture

The two compute hosts run identical stacks; project placement is per-project
desired state (`target_servers`) — a project runs where it declares, and the
HAProxy edge on every host routes to where its backends actually live, so
single-host projects are fine (no round-robin 50% trap). The control plane
itself clusters across both compute hosts; the third, voter host
(`server3`, host_type `vm`, no Firecracker) exists for consensus/quorum
(Patroni raft) and carries no VMs. See `docs/infrastructure.md` (Servers)
and `docs/profiles.md` (host-managed MariaDB/Redis placement).

Each project gets its own VXLAN overlay network (over WireGuard) for Erlang distribution:

- VXLAN bridges: `vxbr-{slug}` with subnet `10.10.{network_id}.0/24`
- VMs get eth1 on the overlay for cluster communication
- ClusterConnector GenServer maintains node connections via CLUSTER_NODES env var
- Oban leader election prevents duplicate cron jobs across nodes
