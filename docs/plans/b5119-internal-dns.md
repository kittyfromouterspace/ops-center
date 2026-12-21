# B-5119: internal names for projects (unbound per host, kept current by fusebox)

## Problem

Nothing inside an installation can reach a project by a stable name. A VM's
address is derived per artifact and changes on every deploy; nothing resolves
`.internal` names; and the edge's port 80 redirects to HTTPS, for which a
`.internal` name has no certificate. Core needs a stable address for an
add-on's API (`base_url`, e.g. the Agents add-on's manifest and approvals).

Guest DNS also rests on a fragile mechanism: systemd-resolved's extra stub
listener on the bridge (`vm-dns.conf`), which only binds if the bridge exists
when resolved starts, plus the B-199 rebind unit as a workaround.

## Design

1. **unbound per host, internal listeners only** (ported from the maintainers'
   fleet, where it has run since 2026-12-17):
   - bound to the bridge gateway (the address guests already use as their
     nameserver) and loopback; the nftables accept rules for guest DNS
     (bridge subnet → port 53) stay as they are; never an open resolver;
   - `local-zone: "internal." static`, so unknown `.internal` names answer
     NXDOMAIN locally;
   - forwarders from inventory, with `serve-expired` so an upstream flap gives
     stale answers instead of NXDOMAIN;
   - `remote-control` on a local Unix socket only, for runtime zone updates;
   - static names from `unbound_internal_hosts`;
   - retires `vm-dns.conf` and the B-199 rebind unit (now in the nftables
     role), in a cutover order that frees port 53 before unbound starts.
2. **Names follow the VMs** (host agent, ops-center-host, same ticket):
   `Fusebox.InternalDns` builds `<slug with - for _>.internal → [running web
   VM IPs]` from `BackendRepointer.cluster_web_ips_scan/0` (this host and
   every peer), on a tick and after swaps, and applies changes through two
   new subcommands of the typed helper `fusebox-priv`:
   - `dns-set NAME IP...`: NAME must be `<label>.internal`; each IP must be
     inside the configured VM subnets;
   - `dns-clear NAME`;
   - each runs a fixed `unbound-control` argv.
   So a compromised agent account cannot point any other name anywhere.
   When a peer does not answer, its names are left alone (not cleared).
3. **Monitoring:** unbound is a watched unit; the NxdomainSpike rule and
   runbook are ported.
4. **Docs:** addons.md (base URL `http://<slug-dashed>.internal:<port>`),
   infrastructure.md, upgrading.md.

## Tests

- Core: unbound template rendering (listeners, zone, remote-control), the
  NxdomainSpike rule, `lint_ansible`.
- Host agent: the desired-record computation (pure), diffing against what was
  applied, peer-incomplete behaviour; `fusebox-priv` accepts and refuses
  names/IPs as specified (dry-run).
