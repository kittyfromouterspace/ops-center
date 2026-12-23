# OpsCenter

Read [AGENTS.md](AGENTS.md) first: it carries the gate command, coding
conventions and the shared docs this repo follows.

## System overview

OpsCenter is a self-hosted control plane for fleets of Firecracker micro-VMs
on a small number of hosts. **Stack**: Elixir / OTP (see `.tool-versions`),
Phoenix + LiveView, Ash Framework, PostgreSQL, Oban, Cloak encryption.

Three deployment components:

- **OpsCenter** (this repo) — desired state, reconciliation, secrets,
  monitoring, ticketing, the MCP/agent plane and the web UI.
- **Build agent** (`ops-center-builder`) — claims queued builds and produces
  content-addressed release artifacts per stack profile.
- **Host agent / Fusebox** (`ops-center-host`) — Firecracker VM lifecycle,
  image assembly and edge (HAProxy) rendering on each host. OpsCenter and the
  build agent reach it over Erlang distribution RPC.

### Deploy flow (declarative reconciliation)

```
git push → webhook → OpsCenter → ProjectIntent.desired_version
                                        ↓
                    SyncIntent recomputes desired_config_hash
                                        ↓
                        Reconciler (PubSub-driven), per (project, host):
                        intent vs replica vs artifact
                                        ↓
           :converged | :apply_version | :apply_config | …
                                        ↓
       shadow mode (default): record decision only
       authoritative mode: Actuator drives the host agent
```

The webhook only records a fact; build, distribution, VM start, env regen and
edge registration are reconciliation outputs. The standing contract for
control-plane work is [docs/manifest.md](docs/manifest.md).

### Secrets

Secrets are encrypted at rest (Cloak AES-256-GCM). ContainerBindings map
secrets to project env vars; any mutation recomputes the project's
`desired_config_hash` (secrets are fingerprinted, never decrypted), and the
reconciler applies config drift through the host agent.

### Key directories

```
lib/ops_center/domain/          # Ash resources
lib/ops_center/control_plane/   # reconciliation, intents, env building
lib/ops_center/infrastructure/  # service clients and provisioners
lib/ops_center/jobs/            # Oban workers
lib/ops_center/monitoring/      # alert rules
lib/ops_center_web/             # router, controllers, LiveViews, plugs
infrastructure/                 # generic Ansible roles, example inventory, runbook templates
docs/                           # product documentation
```

## Documentation

- [docs/playbook/](docs/playbook/README.md) — hard contracts for any change.
- [docs/architecture.md](docs/architecture.md) — architecture and supervision tree.
- [docs/deployment-pipeline.md](docs/deployment-pipeline.md) — deploy flow and env lifecycle.
- [docs/profiles.md](docs/profiles.md) — stack profiles and the guest contract.
- [docs/development.md](docs/development.md) — local setup and testing.
- [docs/infrastructure.md](docs/infrastructure.md) — host services, networking, Ansible roles.
- [docs/crons.md](docs/crons.md) — project crons run by the control plane (B-21).

Your organisation's own runbooks, inventory and operational history belong in
its private fork of `ops-center-mgmt`.

## Conventions

- Changes to host services go through Ansible roles in `infrastructure/roles/`
  so they are reproducible; update the matching runbook template and docs.
- Security-relevant changes need a failing test first (see `risk_paths` in
  `.opscenter/repo.json`).
- Never commit secrets, real host addresses, tenant data or personal data.
