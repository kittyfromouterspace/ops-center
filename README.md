# OpsCenter

Self-hosted infrastructure control plane: declarative reconciliation of
Firecracker micro-VM fleets, sealed-secret management, monitoring, and an
agent/MCP management plane — for fleets running many small production
services on a handful of hosts.

You declare desired state (projects, placements, versions); OpsCenter
converges the fleet to it: building release artifacts, assembling VM
images, starting/swapping micro-VMs, rotating secrets, and reporting
health — with a full audit trail of every decision. Framework stacks are
first-class: Phoenix/OTP, Laravel, plain PHP, Next.js, Flask and static
sites build, deploy and run through the same machinery, backed by
host-managed PostgreSQL, MariaDB or Redis as the stack requires.
Backlog ticketing is provider-based (local store, GitHub Issues, or Jira
projection); agents work through the built-in MCP surface.

## The pieces

| Repo | Role |
|---|---|
| [ops-center](https://github.com/kittyfromouterspace/ops-center) (this repo) | Control plane: desired-state reconciliation, secrets, ticketing, MCP/agent plane, web UI |
| [ops-center-builder](https://github.com/kittyfromouterspace/ops-center-builder) | Build agent: claims queued builds in its own VM, produces content-addressed artifacts per stack profile |
| [ops-center-host](https://github.com/kittyfromouterspace/ops-center-host) | Host agent (Fusebox): Firecracker VM lifecycle, image assembly, HAProxy edge rendering on each fleet host |
| [opscenter-runtime](https://github.com/kittyfromouterspace/opscenter-runtime) | Integration libraries apps link against: sealed-secret bootstrap, heartbeat, health, metrics (Elixir, PHP, Python) |
| [ops-center-ui](https://github.com/kittyfromouterspace/ops-center-ui) | Shared LiveView components and design tokens |
| [ops-center-mgmt](https://github.com/kittyfromouterspace/ops-center-mgmt) | Forkable template for your organisation's OpsCenter layer: agent context, runbooks, Ansible inventory/group_vars with your real domains and secrets |

The control plane talks to host agents over Erlang distribution RPC.
Guest freedom is deliberate: any stack that honours the guest contract
(`bin/<slug> daemon|stop`, `bin/migrate`, `/health`) runs unmanaged by
framework-specific code paths. See `docs/profiles.md` for the stack
profiles, guest contract, and host-managed MariaDB/Redis design.

## Requirements (development)

- Elixir ~> 1.20 / OTP 29 (see `.tool-versions`)
- PostgreSQL (dev database `ops_center_dev`)
- Node not required for the server; frontend assets are built by
  Tailwind/esbuild via `assets.setup`

Sibling dependencies (`ops_center_runtime`, `ops_center_ui`) resolve from
their GitHub `v1.1.0` tags, so a standalone clone compiles as-is.

## Quickstart

```sh
mix setup        # deps.get, database create/migrate, assets, seeds (one demo project)
mix phx.server   # http://localhost:4000
```

Seeds create a single demo project so the UI and reconciler surfaces are
populated immediately. A production fleet install runs the control plane
as a managed micro-VM on hosts provisioned by the Ansible inventory in
`infrastructure/` (your fork of `ops-center-mgmt` carries the real
inventory, domains and vault) — see `docs/infrastructure.md` and the
playbooks under `infrastructure/runbooks/`.

## Documentation

- `docs/host-os.md` — supported host OS (Debian 13 recommended, Ubuntu
  26.04 supported), root-on-ZFS install, distro differences
- `docs/profiles.md` — framework stack profiles, guest contract,
  MariaDB/Redis host services, replication/failover procedures and the
  live proofs behind them
- `docs/ticketing.md` — backlog providers (local / GitHub Issues / Jira),
  projection and sync model
- [Quality gates catalogue](https://github.com/kittyfromouterspace/opscenter-runtime/blob/main/docs/quality-gate.md)
  — the canonical gate steps every repo in the fleet runs

## Status & licence

Current release: **v1.1.1** (see `docs/upgrading.md` when coming from an
earlier version, and `docs/release-signing.md` to verify a tag). Apache-2.0 — see `LICENSE` and `NOTICE`.

OpsCenter is distributed as source only: there are no prebuilt binaries,
images or GitHub releases, and no hosted CI. Every installation builds its
own release from a tagged checkout.
The `ops-center-mgmt` template is yours to fork: everything
organisation-specific (domains, hosts, credentials, Jira/GitHub wiring)
belongs in your fork, never upstream.
