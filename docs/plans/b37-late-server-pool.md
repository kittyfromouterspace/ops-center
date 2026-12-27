# B-37: a server added to target_servers later gets a pool, and no foreign-subnet fallback

## Problem

On 2026-12-23 server2 was added to a project's `target_servers` in the UI after
provisioning. The reconciler started the server2 VM at once, but no
`ServerNetworkPool` existed for (project, server2): pools are made by
provisioning and by `NetworkPoolBackstop`, which runs hourly.
`Actuators.Fusebox.resolve_vm_ip/4` got `:no_pool` and fell back to
`project.vm_ip` (172.20.1.21, server1's /24). The VM booted with that address
and server2's gateway: unreachable, no app heartbeat, never in the project's backend.

## Design

1. **Ensure the pool where the IP is needed.** On `:no_pool`, `resolve_vm_ip`
   runs the planner for exactly that (project, server):
   `NetworkPoolPlanner.ensure_pool_for(project_id, server_id)`. It uses the same
   reads and carving as `reconcile_all/1` (all pools, reserved IPs, live VM
   addresses: B-798), restricted to one pair, and is idempotent. Then the
   resolve runs once more.

   Why here, not on the `target_servers` save: every path that places a VM goes
   through `resolve_vm_ip` (UI, MCP, composition, a future API, a restored DB),
   while hooking every write path would miss the next one. The backstop stays
   as the hourly safety net and for widening.

2. **Subnet-aware static fallback.** `project.vm_ip` is used only when it lies
   in the target server's fc-bridge /24 (`Topology.fc_bridge_subnet/1`).
   Otherwise, fail closed with `{:error, :no_ip}`, logged at error level, the
   same as when there is no static IP (B-463). The reconciler already surfaces
   `:no_ip` as an actuation failure (outcome=failed on the dispatch row, /drift),
   so nothing boots on an address that can't work.

## Tests (first, red then green)

- A server with no pool: `resolve_vm_ip` creates the pool and returns an
  address inside that server's /24.
- A static `vm_ip` from another server's /24, no pool possible: `:no_ip`.
- A static `vm_ip` in the server's own /24, no pool possible: still used.
- Mutation: removing either fix fails its test.

## Out of scope / follow-up

`deployment_status` reports a replica `converged`/`health ok` while its app has
no heartbeat (`app_probe_status: no_ip`). Filed as a follow-up unless trivially
fixable here.
