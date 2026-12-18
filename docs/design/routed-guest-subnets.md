# Design: routed guest subnets instead of mesh masquerade

Status: design only. Nothing in the ruleset changes until the fixture
expectations below hold. Enforcement waits on the fixture-first contract for
firewall changes.

## Problem

`table ip nat` ends with `oifname "wg0" masquerade`. Every guest flow that
crosses the mesh is rewritten to the sending host's mesh address, so the
receiving host cannot tell a guest from a host. Its input rules trust mesh
host addresses for the database (5432), the VXLAN underlay (4789), the host
agent's distribution (4369, 9200-9210) and SSH. Credentials still guard
those services, but the network layer cannot tell which side a packet came
from. The masquerade also makes the source of a reply ambiguous, because it
equals the host's own mesh address, which has caused distribution flaps
before.

Today the flow matrix models this honestly: a remote guest arrives as
`mesh_host` (see the `remote_guest` note in
`infrastructure/firewall/flow_matrix.json`).

## Target

1. **Cryptokey routing.** Each peer's guest bridge subnet is in that peer's
   WireGuard `AllowedIPs`. The `wireguard` role already renders
   `<mesh /32>, <peer bridge subnet>`. Keep the overlap rule: never route a
   shared overlay range over the mesh.
2. **No mesh masquerade.** Drop `oifname "wg0" masquerade`. Remote hosts see
   real guest source addresses.
3. **Explicit cross-host guest flows.** On the receiving host, accept
   `ip saddr <peer guest subnets>` only for the named ports: the connection
   pooler (6432) and read proxy (6433), the search frontend (7700), the
   per-project application ports between VMs of the same project, and the
   control-plane VM to the remote host agent (the marked RPC set only).
4. **Narrow forwarding.** Replace `iifname "fc-bridge" oifname "wg0" accept`
   and `iifname "wg0" oifname "fc-bridge" accept` with rules scoped to the
   peer guest subnets and the named ports, keeping the existing marked-RPC
   accept and the unmarked drop.

## Negative-path fixture expectations

The checker gets a `remote_guest` zone whose source is a peer's guest subnet
arriving on `wg0` (already declared). Before enforcement, add these
expectations to the matrix together with the ruleset change, and keep them
as regression fixtures in `test/ops_center/firewall/check_test.exs`:

| From `remote_guest` (`172.20.2.50` on `wg0`) to this host | Expected |
|---|---|
| tcp/5432 (database) | drop |
| udp/4789 (VXLAN underlay) | drop |
| tcp/4369, tcp/9200-9210 (host-agent distribution), unmarked | drop |
| tcp/22 (SSH) | drop |
| tcp/5010, tcp/8008 (consensus) | drop |
| tcp/5140 (log syslog), tcp/9429 (log store) | drop |
| tcp/9090 (host-agent HTTP) | drop |
| tcp/6432, tcp/6433 (pooler, read proxy) | accept |
| tcp/7700 (search frontend) | accept |

For `mesh_host` (a peer host's own mesh address) the current allow set is
unchanged. A guest must no longer be able to obtain it.

Forward-path expectations need forward-hook evaluation, which the checker
does not support yet. They are a prerequisite of step 4: a guest on host A
reaching a VM of another project on host B is dropped, and a VM of the same
project on its application port is accepted.

## Rollout

Per host pair, behind a role flag (`nftables_mesh_masquerade: true` by
default):

1. Ship the explicit `ip saddr <peer guest subnets>` accepts first. They are
   inert while the masquerade remains.
2. Add `log` rules ahead of the mesh-trusting accepts for guest-subnet
   sources and run them for a day.
3. Flip the flag on one pair, confirm cross-host pooler, search and
   control-plane RPC from the logs and probes, then remove the masquerade
   fleet-wide.
4. Narrow the forward rules (step 4) once forward-path evaluation exists in
   the checker.

## Acceptance

- The checker passes on the example render with the `remote_guest`
  expectations above.
- From a guest, a remote host's 5432, 4789, 4369 and 9200 are refused unless
  explicitly granted.
- The mesh path has no masquerade, so the reply-source ambiguity cannot
  recur.
