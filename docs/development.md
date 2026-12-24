# Development Guide

## Prerequisites

- Elixir 1.20.5 / Erlang OTP 29 (managed via asdf/mise, see `.tool-versions`; `mix.exs` requires `~> 1.20`)
- PostgreSQL (local instance for dev)
- Frontend assets are built by the `assets.setup`/`assets.build` mix aliases (Tailwind + esbuild binaries); Node.js is not required

## Setup

```bash
# Install dependencies and set up database
mix setup

# Start the dev server
mix phx.server

# Or with IEx shell
iex -S mix phx.server
```

The dev server runs at `http://localhost:4000`. Live Debugger is available at port 4011.

## Configuration

### Dev Config

- **Database**: `ops_center_dev` on localhost (postgres/postgres)
- **Cloak key**: Hardcoded dev key in `config/dev.exs`
- **Mailer**: Local adapter (emails viewable in dev mailbox)
- **GitHub webhook secret**: `"dev-webhook-secret"`

### Environment Variables

See `config/runtime.exs` for all production env vars. Key ones:

| Variable | Purpose |
|----------|---------|
| DATABASE_URL | PostgreSQL connection (URL-encoded password) |
| SECRET_KEY_BASE | Phoenix session signing |
| TOKEN_SIGNING_SECRET | AshAuthentication token signing |
| CLOAK_KEY | Secret encryption key (base64-encoded 32 bytes) |
| PHX_HOST | Public domain name |
| BREVO_API_KEY | Email through Brevo (optional; needs MAIL_FROM_ADDRESS) |
| POSTMARK_SERVER_TOKEN | Email through Postmark (optional) |
| MAIL_PROVIDER | `brevo`, `postmark` or `none`; required only when both keys are set |
| MAIL_FROM_ADDRESS / MAIL_FROM_NAME | From of every mail (Brevo: a verified sender) |
| (none of the mail variables set) | Brevo with `smtp/BREVO_API_KEY` and `smtp/MAIL_FROM_ADDRESS` from the secret store, read for every mail |
| GITHUB_WEBHOOK_SECRET | Webhook signature verification |
| INTERNAL_API_TOKEN | Build Agent communication |
| HOST_DAEMON_TOKEN | Host Daemon authentication |
| CLUSTER_NODES | Erlang distribution (comma-separated node names) |

## Quality Gates

No git hooks (retired in B-2001 — they were per-clone and invisible; the checks
live in the quality gate). Run the profiles deliberately:

**precommit** (fast, run before committing): `scripts/quality.sh precommit`
- `mix format` (auto-formats changed files — commit the result)
- `mix compile --warnings-as-errors`
- `mix deps.unlock --unused`
- `mix opscenter.lint_runbooks`
- `mix opscenter.lint_ansible`
- `mix opscenter.check_deps`
- `mix ash_postgres.generate_migrations --check` + staged-migration porcelain check

**prepush** (slow, run before pushing): `scripts/quality.sh prepush`
- `mix test`
- `scripts/check-legacy-backlog.sh`
- `mix deps.audit`
- `mix sobelow --exit --skip`
- `mix falco.check`

`scripts/quality.sh fix` repairs what is mechanically repairable (formatting)
and reports what it touched; `scripts/quality.sh gate` runs everything back to
back before a PR.

The public repositories run no hosted CI (GitHub Actions is disabled: a CI
that runs on pull requests executes untrusted code). The gate runs locally;
if your fork wants CI, run the same command on infrastructure you control.

With ops-center-agent installed, its harness can run the gate for you instead
(B-54): push your branch and run `scripts/gate-claim --harness-only`. The
agent checks out exactly that commit, runs this repository's gate, and posts
`ops-center/quality-gate` as a GitHub App. Set `OPS_CENTER_AGENT_URL` (the
agent's base URL) and `OPS_API_KEY` (your ops-center key). Without
`--harness-only` the script reuses your green local report for the commit
(or runs the gate) and the harness re-checks it. `--project` names the
agent's project when it differs from the repository's name. The script acts
on the repository you run it in, so host and builder checkouts can use
core's copy.

Note: Colocated Phoenix hooks (in `lib/`) require `mix compile` before `mix assets.deploy` to generate the hook JS files.

## Project Structure

```
lib/ops_center/
├── domain.ex                    # Ash domain definition
├── domain/
│   ├── server.ex                # Server resource
│   ├── project.ex               # Project resource
│   ├── vm.ex                    # VM resource
│   ├── database.ex              # Database resource
│   ├── deployment.ex            # Deployment resource
│   ├── release.ex               # Release resource
│   ├── health_check.ex          # Health check resource
│   ├── metric.ex                # Metric resource
│   ├── metric_helpers.ex        # Metric query helpers
│   ├── build_job.ex             # Build job resource
│   ├── maintenance_window.ex    # Maintenance window resource
│   ├── secret.ex                # Encrypted secret resource
│   ├── container_binding.ex     # Secret → env var mapping
│   ├── container_secret_resolver.ex  # Resolves bindings to decrypted values
│   ├── project_membership.ex    # User-project roles
│   ├── backup.ex                # Backup records
│   ├── alert.ex                 # Alert resource
│   └── alert_notification.ex    # Alert notification audit
├── accounts.ex                  # Auth domain definition
├── accounts/
│   ├── user.ex                  # User resource (AshAuthentication)
│   ├── token.ex                 # Auth tokens
│   ├── backup_code.ex           # TOTP recovery codes
│   └── auth_event.ex            # Auth audit log
├── infrastructure/
│   ├── consul_client.ex         # Consul HTTP API
│   ├── prometheus_client.ex     # Prometheus queries
│   ├── local_metrics.ex         # :os_mon fallback metrics
│   ├── firecracker_manager.ex   # VM management via SSH/Host Daemon
│   ├── ssh_provisioner.ex       # Project provisioning + env files
│   ├── backup_manager.ex        # Backup operations
│   ├── postgres_monitor.ex      # PostgreSQL stats
│   ├── ansible_runner.ex        # Ansible playbook execution
│   ├── github_client.ex         # GitHub API
│   ├── github_provisioner.ex    # GitHub deploy keys + webhooks
│   └── build_agent_client.ex    # Build Agent HTTP client
├── jobs/
│   ├── metrics_collector.ex     # Cron: collect metrics
│   ├── health_checker.ex        # Cron: sync health checks

│   ├── consul_synchronizer.ex   # Cron: sync Consul servers
│   ├── container_synchronizer.ex # Cron: sync Consul services → VMs
│   ├── database_monitor.ex      # Cron: monitor PostgreSQL
│   ├── database_backup.ex       # Cron: daily backups
│   ├── consul_health_registrar.ex # Cron: re-register with Consul
│   ├── deployment_reconciler.ex # GenServer: reconcile orphaned deploys
│   ├── env_regen_worker.ex      # On-demand: regenerate env files
│   └── provision_worker.ex      # On-demand: provision projects
├── notifications/
│   └── alert_mailer.ex          # Alert/recovery email sender
├── victoria_logs/
│   ├── client.ex                # VictoriaLogs HTTP queries
│   ├── log_shipper.ex           # Log forwarding GenServer
│   └── logger.ex                # Custom Logger backend
└── pub_sub/
    └── broadcaster.ex           # PubSub subscribe/broadcast helpers
```

## Build Agent

The Build Agent is a separate Elixir application in `build_agent/`:

```
build_agent/
├── lib/build_agent/
│   ├── application.ex       # Supervision tree
│   ├── build_pipeline.ex    # Git clone, compile, release, tarball
│   ├── deploy_pipeline.ex   # Image inject, VM swap, health check
│   ├── build_tracker.ex     # In-memory build state (Agent)
│   ├── callback_client.ex   # OpsCenter status/log reporting
│   ├── host_daemon_client.ex # Host Daemon HTTP client
│   └── router.ex            # HTTP API (POST /builds, GET /builds/:id)
└── mix.exs
```

It runs independently in the Build VM and communicates with:
- **OpsCenter** via callback URL (status updates, log streaming)
- **Host Daemon** via HTTP (VM management, file operations)
- **GitHub** via SSH (git clone/pull)

## Testing

```bash
# Run all tests
mix test

# Run specific test file
mix test test/ops_center/domain/project_test.exs

# Run with verbose output
mix test --trace
```

Test config uses:
- Separate database: `ops_center_test` with Ecto sandbox
- Swoosh test adapter (no real emails)
- Oban manual mode (no automatic job execution)
- Fast bcrypt (log_rounds: 1)

## Database Migrations

```bash
# Create a new migration
mix ash.gen.migration <description>

# Run migrations
mix ash.migrate

# Rollback
mix ecto.rollback
```

The project has 20 migrations covering all Ash resources, authentication, security features, and clustering support.

## Useful IEx Commands

```elixir
# List all servers
Ash.read!(OpsCenter.Domain.Server, authorize?: false)

# Get a project
Ash.get!(OpsCenter.Domain.Project, project_id, authorize?: false)

# Resolve secrets for a project
OpsCenter.Domain.ContainerSecretResolver.resolve("blog_app")

# Trigger env regeneration
project = Ash.get!(OpsCenter.Domain.Project, project_id, authorize?: false)
OpsCenter.Infrastructure.SshProvisioner.regenerate_env_file(project)

# Check Consul services
OpsCenter.Infrastructure.ConsulClient.list_services()

# Check cluster nodes
Node.list()
```
