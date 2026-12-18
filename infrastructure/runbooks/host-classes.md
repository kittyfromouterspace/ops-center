# Host classes — adding & removing fleet hosts

The fleet is two tiers (project `fleet-host-classes-2026`, B-239/B-206/B-240).
Inventory: `infrastructure/inventories/production/hosts.yml`.

## The model

**Tier 1 — core infrastructure** (`core` = `compute` + `db_voters`): on the
WireGuard mesh, OpsCenter-managed, reboot-safe by role.

| Class | Members | Runs |
|---|---|---|
| `compute` | server4, server5 | Firecracker + Fusebox + HAProxy + Meilisearch (**serve**) + PG primary/replica |
| `build_hosts` | server6 | Firecracker + Fusebox + Meilisearch (**build-dedicated**, B-267 sole indexer) + ephemeral job/runner VMs. **Never serves**: no HAProxy pool, no PG. On the mesh + Fusebox cluster. (B-264, B-3217) |
| `db_voters` | server3 | PG streaming replica + Patroni raft voter + Tarsnap backup. **No** Firecracker/HAProxy/Fusebox/Meili. nofailover. |

Two derived groups stitch the classes to plays:
- **`firecracker_hosts`** = `compute` + `build_hosts` — every Firecracker/Fusebox/
  Meili host. The host-stack plays iterate it (firecracker, podman, meili, fusebox,
  nftables, image_cleanup, base images) so a build host gets the same substrate
  as compute **without** being a serving backend.
- **`core`** = `compute` + `build_hosts` + `db_voters` — every WireGuard-mesh
  member. Mesh/base/security/vlogs plays iterate it.

`site.yml` targets by these groups: `core` (base, ssh, wireguard, vlogs, falco),
`firecracker_hosts` (firecracker, fusebox, meili, nftables, cleanup, base images),
`compute`-only (haproxy, pgbouncer, per-project cluster networks),
`compute:db_voters` (patroni), `core:!build_hosts` (db_backup). Per-server IPs
derive from the `serverN` ordinal (`OpsCenter.Topology` / Jinja): WG `10.80.N.1`,
fc-bridge `172.20.N.1`.

**Capability model.** Each class group_vars advertises `host_capabilities` (e.g.
compute `[firecracker, fusebox, haproxy_serve, meili_serve, postgres]`,
build_hosts `[firecracker, fusebox, meili_build, runner]`, db_voters
`[postgres_voter, tarsnap_backup]`). It is inert metadata today — the forward axis
for "what does this host do" that roles can migrate to gating on as the fleet
grows, instead of hardcoding group names. `meili_build` vs `meili_serve` is the
load-bearing build-host distinction.

**Tier 2 — project nodes** (`project_nodes`): hosts that exist to serve ONE
project, typically **off the WireGuard mesh**, minimal footprint, reporting via a
token-guarded pull (not BEAM distribution). Each is tagged `project: <slug>` +
`node_role: <role>`. They appear in **no** core peer list (WireGuard, Patroni
raft, fusebox cluster, HAProxy backends). Naming: plain `vmN` ordinals, e.g.
`vm1` (`project: example_app`, `node_role: worker`). Human SSH access on this tier comes from role `github_ssh_keys`
(`https://github.com/<user>.keys`; list in
`inventories/<yours>/group_vars/project_nodes.yml`).

## Add a compute host (serverN)

1. Inventory: add `serverN` under `compute` with the non-derivable facts only —
   `ansible_host`, `ansible_port`, `wireguard_ip` (`10.80.N.1`),
   `wireguard_public_key`, `fc_bridge_subnet`/`fc_bridge_ip`,
   `firecracker_external_iface`, `fusebox_cluster_bridges`, `firewall_dnat_rules`.
2. Register it in the control plane: a `servers` row + add the name to
   `FLEET_SERVERS` (ops_center `project.config`) so `Topology`/`configured_servers`
   resolve it. No code change (B-171).
3. Provision: `ansible-playbook -i inventories/production/hosts.yml
   playbooks/bringup-new-server*.yml -l serverN`, then `site.yml -l serverN`.
4. Verify: WireGuard peers on every core host, `patronictl list`, fusebox cluster
   `connected_peers == peers`, `/drift` shows the new replicas converging.

## Add a build host (serverN) — build-only Meili-index / runner

A build host is a Firecracker/Fusebox host that **builds/indexes but never
serves** (B-264). server6 is the reference; the box must be SSD
(Meili is mmap'd LMDB — HDD is a non-starter) with enough RAM to cache the index.

1. **Reinstall to Linux + ZFS** from the hosting provider rescue system, same flow as the
   compute boxes (your root-on-ZFS bootstrap), with datasets on rpool and no
   PostgreSQL dataset. Confirm the disk `by-id` paths in rescue.
2. **Inventory:** add `serverN` under **`build_hosts`** (not `compute`) with the
   non-derivable facts: `ansible_host`, `ansible_port`, `wireguard_ip`
   (`10.80.N.1`), `wireguard_public_key` (generate on the box: `wg genkey`),
   `fc_bridge_subnet`/`fc_bridge_ip` (`172.20.N.1`),
   `firecracker_external_iface`. **No** `firewall_dnat_rules` /
   `fusebox_cluster_bridges` (runs no serving VMs). Class config lives in
   `group_vars/build_hosts.yml` (Meili `build` role + indexing budget +
   `host_capabilities`).
3. **Paste the real WireGuard public key** into the inventory before applying the
   wireguard role — until then the peer it adds to the other core hosts is a
   placeholder. (Adding a build host to `core` deliberately adds a wg peer + a
   fusebox cluster node on every other core host — the intended mesh join.)
4. **Register in the control plane:** a `servers` row + add the name to
   `FLEET_SERVERS` (B-171). It is a placement/index target, not a serving replica.
5. **Provision:** `ansible-playbook playbooks/bringup-new-server.yml -l serverN`
   (lockout-safe base), then `site.yml -l serverN` — it runs the `core` +
   `firecracker_hosts` plays and **skips** haproxy/patroni/pgbouncer/
   db_backup/per-project-cluster-networks by class.
6. **Verify:** WireGuard peers on every core host; fusebox cluster
   `connected_peers == peers` (includes serverN); Meili container up in `build`
   mode and **absent from the HAProxy search pool** (`/etc/haproxy/services.d/`
   has no backend for it); `/drift` shows the host. It serves no tenant HTTP.

## Add a project node

1. Inventory: add the host under the `project_nodes` group (or a child group), with `ansible_host`/`ansible_port`/`ansible_user` and the ownership
   tags `project: <slug>` + `node_role: <role>`.
2. Give it a minimal, dedicated provisioning playbook (base hardening + the
   project's agent role) — **never** include core roles
   (wireguard/patroni/fusebox/haproxy/meilisearch). Pair `project_node_baseline` with the project's own role.
3. Wire the inbound report path (token-guarded pull the fleet polls) rather than
   joining the mesh. The owning project alerts on it (e.g. via the node's
   `status.json`).
4. If it needs to reach fleet services, allow only the specific compute public IPs
   (a per-role `*_allowed_sources` list). It is off-mesh by default — keep the trust
   boundary explicit.

## Decommission a host (the B-168 sequence)

1. Drain: move all tenant VMs/roles off it; confirm every project still has ≥2
   live replicas (compute) or quorum holds (db_voter).
2. Patroni (if a voter): `syncobj_admin -remove` from the running raft
   (quorum-safe, no restart) and update the partner_addrs; **single-node-first** is
   a data-safety invariant — never let empty replicas form a majority.
3. WireGuard: remove the peer (the `wg0.conf.j2` template iterates the live `core`
   group, so dropping the host from inventory drops the peer on the next render +
   `wg syncconf`).
4. Control plane: strip the host from `present_on_servers`, delete its
   `server_network_pools`, mark the `servers` row `offline` (don't hard-delete —
   `reconciler_decisions` reference it under RESTRICT). Reduce `FLEET_SERVERS`.
5. Inventory: remove the host. Cancel at the provider.

> History: server1/server2 (the old i7/HDD boxes) were decommissioned this way and
> cancelled at the hosting provider 2026-06-17 (B-168).
