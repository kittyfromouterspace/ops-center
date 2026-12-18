# Deployment Pipeline

OpsCenter uses a three-component deployment architecture: **OpsCenter** (orchestrator), **Build Agent** (compiler), and **Host Daemon** (VM manager). This separation allows OpsCenter to deploy itself without a chicken-and-egg problem.

## Components

### OpsCenter (Orchestrator)
- Receives GitHub webhooks or manual deploy triggers
- Creates Deployment records and tracks status
- Regenerates env files from container bindings before each deploy
- Triggers builds via HTTP to the Build Agent
- Receives status callbacks from Build Agent

### Build Agent (`build_agent/`)
- Separate Elixir app running in the Build VM (172.20.0.11)
- Handles: git clone, deps, compile, assets, OTP release, tarball creation
- Handles: image injection, VM lifecycle, health checks
- Communicates with Host Daemon via HTTP for VM operations
- Reports status/logs back to OpsCenter via callback URL

### Host Daemon (`fc-hostd`)
- Python HTTP API running on bare metal (port 9090)
- Wraps `fusebox-ctl` commands as REST endpoints
- Token-authenticated, bound to fc-bridge (172.20.0.1)
- Allows VMs to manage other VMs without direct SSH to host

## Deployment Flow

### Automated (GitHub Push)

```
1. Developer pushes to GitHub
       │
2. GitHub webhook → OpsCenter /api/webhooks/github
       │
3. Verify HMAC-SHA256 signature (per-project or global secret)
       │
4. Upsert ProjectIntent with desired source ref
       │
5. Enqueue BuildQueue row (project_id, source_ref, branch)
       │
6. Build Agent QueuePoller claims row via /api/internal/build-queue/claim
   └── Atomic SKIP LOCKED claim, per-project serialization
       │
7. Build Agent: BuildPipeline
   ├── git clone/pull repo
   ├── mix deps.get
   ├── MIX_ENV=prod mix compile
   ├── mix assets.deploy
   ├── mix release
   └── Create tarball: /tmp/{slug}_{version}.tar.gz
       │
8. Build Agent: DeployPipeline (per target server)
   ├── copy_release    — Upload tarball to host
   ├── image_inject    — fusebox-ctl image-inject (base + tarball → new image)
   ├── stop_old        — Stop existing VM
   ├── start_vm        — Start new VM with --memory, --cpu, --ip, --cluster-bridge, --cluster-ip
   ├── push_env        — Copy /etc/firecracker/{slug}.env → VM /etc/app.env
   ├── start_app       — Source env + start OTP release (daemon mode)
   ├── migrate         — Run Ecto migrations (primary server only)
   ├── health_check    — HTTP GET {health_path} until 200
   └── haproxy_register — Register service with HAProxy via Fusebox.HAProxy RPC
       (no -current.ext4 symlink — VMs are started by content-addressed hash)
       │
9. Build Agent → POST callback to OpsCenter /api/internal/deployments/:id/status
   └── Deployment status: :completed or :failed
       │
10. Reconciler.Loop verifies convergence on all servers
    └── ReplicaState updated with observed_version, health status
```

### Manual (UI)

Same flow, triggered from ProjectLive "Deploy" button instead of webhook. The user selects a branch and OpsCenter generates a version timestamp.

### Manual (Runbook)

For emergency deploys without OpsCenter, see `infrastructure/runbooks/build-and-deploy.md`. The manual process uses `fusebox-ctl` directly on the host.

## Environment Variables

### How Env Vars Flow to VMs

```
Secrets (encrypted in DB)
    │
    ▼
ContainerBindings (project_slug + env_var_name → secret_service/key)
    │
    ▼
ContainerSecretResolver.resolve(slug)
    │ Decrypts all bound secrets
    ▼
SshProvisioner.regenerate_env_file(project)
    │ Builds env content with:
    │   - Core vars: PHX_SERVER, PORT, PHX_HOST, DATABASE_URL, SECRET_KEY_BASE
    │   - Cluster vars: RELEASE_DISTRIBUTION, RELEASE_COOKIE, CLUSTER_NODES, CLUSTER_IP, RELEASE_NODE
    │   - User bindings: All resolved container bindings
    ▼
Write to /etc/firecracker/{slug}.env on host (via Host Daemon API)
    │
    ▼
push_env: Copy host file → VM /etc/app.env
    │
    ▼
VM init script: set -a; . /etc/app.env; set +a
    │
    ▼
OTP release starts with all env vars available
```

### When Env Files Are Regenerated

1. **Every deploy** — `EnvBuilder` regenerates before the Build Agent starts
2. **Secret changes** — SecretsLive UI triggers `EnvRegenWorker` for affected projects
3. **Manual** — "Regenerate Env" button on ProjectLive
4. **Initial provisioning** — ProvisionWorker creates the first env file

### Core Variables (always included, cannot be overridden by bindings)

- `PHX_SERVER=true`
- `PORT={project.port}`
- `PHX_HOST={project.domain}`
- `DATABASE_URL=ecto://{slug}:{url_encoded_password}@{pgbouncer_ip}:6432/{db_name}`
  - PgBouncer on bridge gateway: `172.20.0.1`
- `VICTORIALOGS_URL=http://{pgbouncer_ip}:9428` (local VictoriaLogs for log shipping)
- `VICTORIALOGS_REMOTE_ENDPOINTS={name}=http://{wg_ip}:9428,...` (remote VictoriaLogs for cross-server log queries, auto-computed from servers not in target_servers)
- `SECRET_KEY_BASE={from vault}`

### Cluster Variables (included when network_id is set)

- `RELEASE_DISTRIBUTION=name`
- `RELEASE_COOKIE={project.release_cookie}`
- `CLUSTER_NODES={release_name}@{cluster_ip_server1},{release_name}@{cluster_ip_server2}`
- `CLUSTER_IP=10.10.{network_id}.{server_index}` (injected per-server)
- `RELEASE_NODE={release_name}@{cluster_ip}` (injected per-server)

## VM Lifecycle

### Image Structure

- **Base image**: `runtime-base.ext4`: Alpine 3.21 with musl libc (512MB), key-only sshd (B-2526). A rebuilt base reaches a project on its next new build, never on a restart of the same build.
- **Guest kernel**: `/var/lib/firecracker/images/vmlinux`, one per host, read at boot. Firecracker CI `6.18.56` since 2026-11-07 (B-2421).
- **Project artifact**: `{hash}.ext4` — Base + OTP release injected. Content-addressed (sha256).
- **Location**: `/var/lib/firecracker/artifacts/{slug}/{hash}.ext4`
- **No mutable refs.** VMs are started by hash (manifest §1.3).

### VM Init Script

The custom `/sbin/init` inside each VM:
1. Mounts filesystems (/proc, /sys, /dev, /tmp, /run)
2. Configures eth0 (main network: 172.20.0.x)
3. Configures eth1 (cluster network: 10.10.x.x) if CLUSTER_IP present
4. Loads DNS resolvers
5. Sources `/etc/app.env`
6. Starts SSH daemon
7. Starts OTP release in background
8. Keeps PID 1 alive

### Rollback

To rollback, stop the current VM and start a new one using the previous image:
```bash
fusebox-ctl stop {slug}-v{new_version}
fusebox-ctl start {slug}-v{old_version} \
  --image /var/lib/firecracker/images/{slug}_{old_version}.ext4 \
  --memory {mb} --cpu {units} --ip {vm_ip} \
  --cluster-bridge vxbr-{slug} --cluster-ip 10.10.{net_id}.{idx}
fusebox-ctl push-env {slug}-v{old_version} /etc/firecracker/{slug}.env
```

## Content-Addressed Artifacts

OpsCenter communicates with the Build Agent via **Fusebox RPC**, not HTTP. The Build Agent runs inside the build VM (172.20.0.11) and is accessed by executing commands through Fusebox's SSH exec primitive:

```elixir
node = FirecrackerManager.fusebox_node("server1")
:rpc.call(node, Fusebox.SSH, :exec, ["build-vm", "command"], timeout)
```

This works from every server because Fusebox nodes are connected via Erlang distribution over the management VXLAN (10.10.100.x).

**Build queue**: Builds are triggered via a pull-based model. OpsCenter writes `BuildQueue` rows; the Build Agent's `QueuePoller` claims them via the `/api/internal/build-queue/claim` endpoint and executes the build pipeline.

## Release Copy Between Servers

During multi-server deploys, the release tarball must reach all target servers:

1. **Primary server (server1)**: Build Agent SCPs directly from build VM
2. **Secondary servers**: Pull from primary via `http://{primary_wg_ip}:9090`

All cross-server transfers use WireGuard IPs. If WireGuard peers are misconfigured, `copy_release (pull from peer)` fails with `ehostunreach`.

## Build VM

The Build VM (172.20.0.11) is special:
- **Persistent rootfs** (8GB) — deps and _build cached between deploys
- **Tools**: asdf with Erlang 28.3.2, Elixir 1.19.5, Node 22.14.0
- **Systemd service**: `build-vm` on each host
- **Network**: Access to GitHub (for git clone) and host services (for tarball upload)

## Provisioning New Projects

When a new project is added via OpsCenter UI, ProvisionWorker:

1. Creates Linux user and directories on target servers
2. Generates SSH deploy key for GitHub
3. Adds deploy key to GitHub repo
4. Creates GitHub webhook pointing to OpsCenter
5. Creates PostgreSQL database and user
6. Writes initial env file
7. Registers service with HAProxy via Fusebox
8. Marks project as provisioned

## Deployment Concurrency

Only one deployment per project can be active at a time. The system checks for active deployments (status: pending/building/deploying) before starting a new one. The DeploymentReconciler cleans up orphaned deployments on startup (marks >1hr old as failed).

## HAProxy Registration

After each successful deploy:
- `Fusebox.HAProxy.register_service` is called via Erlang RPC
- Fusebox writes a service config file to `/etc/haproxy/services.d/` on the host
- HAProxy is reloaded to pick up the new config
- Routing updates are immediate — no external service discovery needed
