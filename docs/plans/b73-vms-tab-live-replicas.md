# B-73: the VMs tab reads live replicas, not the retired `vms` table

## Problem

Servers → VMs always says "No VMs yet.", also on an installation where every
VM is running. The tab lists `OpsCenter.Domain.Vm`. Nothing has written that
table since Consul was retired; only tests create rows. Two other readers have
the same fault:

- the server page (`ServerLive`): its VM tab and its VM count;
- the ops agent's context (`Agent.ContextBuilder`): "VMs (0 running, 0 stopped)".

The MCP tool `list_vms` moved to `replica_states` (heartbeats) long ago.

A failed read also becomes an empty list, so the tab says "No VMs yet." when
the truth is "could not read".

## Fix

1. New `OpsCenter.Fleet.LiveVms.list/1`, the one place that answers "which VMs
   are there": the `ReplicaState` rows with a `vm_name`, with their mission and
   server, sorted by server and name. It returns `{:ok, rows}` or
   `{:error, reason}`.
   - The host agent reports a replica too, but it runs on the server, not in a
     VM. It is left out.
   - It reads as the actor. System missions are for platform admins only
     (B-5043), so another fleet operator does not see their VMs.
2. A shared `OpsCenterWeb.VmCards.vm_cards/1` for the VMs tab and the server
   page: name, mission, server, address, version, health, last heartbeat.
   - A card links to its mission, which lists the replicas and has the working
     actions. It cannot link to `/vms/:id`: that page needs a `vms` row.
   - A failed read says so and does not claim there are no VMs.
3. The VMs tab follows heartbeats (`:replicas`), at most one read every 5 s.
4. `ContextBuilder` uses the same list and says so when it cannot be read.

## Not in this change

- `/vms/:id` (`VmLive`), the `Vm` resource and its table. The page is no longer
  linked from anywhere, and its start, stop and restart act on `vms` rows.
  Removing them is a follow-up.
- `Project.status` reading `stopped` for a running project. It has a truthful
  successor (`running?`, B-673).

## Tests (first, failing)

- `LiveVms`: lists a heartbeating VM with mission and server; keeps a VM that
  is down; leaves out the host agent and a replica row without a VM; filters
  by server; a non-admin fleet operator does not get system missions.
- VMs tab: shows a replica's VM and links to its mission; a legacy `vms` row
  does not show; follows a heartbeat; a failed read is an error.
- Server page: shows only the VMs of that server, and counts them.
- Agent context: names the running VMs and counts the ones that are down.
