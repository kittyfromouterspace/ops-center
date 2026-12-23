# The /api/internal edge rule allows each host's floating IP

## Problem

Core #98 lets only fleet sources reach `/api/internal/*` through the public
edge. The allowed list is built from the inventory: each host's `ansible_host`
and `fc_bridge_subnet`, the mesh CIDR, loopback, and
`haproxy_internal_api_extra_sources`.

A host that holds a provider failover IP (`floating_ip`, the variable the
`floating_ip` role binds) may send its outbound requests from that address. On
one install, both compute hosts make their `watched_units` and
`security/events` calls from their failover IPs. Without those addresses in the
list, the first haproxy run with the rule would answer those calls 404. The
host agent would stop fetching the units it watches, and security events would
stop arriving.

## Change

The template also adds `hv.floating_ip` for every inventory host where it is
set and not empty. The `floating_ip` role's default is `""`, which means "no
failover IP" and adds nothing.

## Tests first

`internal_api_edge_test.exs` renders the source-derivation block with jinja2
for a sample inventory:

- each `floating_ip` appears in the list;
- an empty or missing `floating_ip` adds nothing;
- `ansible_host`, `fc_bridge_subnet`, the mesh CIDR, loopback and extra
  sources are kept, with no duplicates.
