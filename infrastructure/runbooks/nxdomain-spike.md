# NXDOMAIN Spike (host-scoped DNS failure concentration)

**Symptom:** Many nxdomain/SERVFAIL log lines from *different services* whose
replicas sit on **one physical host**, in a 15-minute window. Per-service
nxdomain findings are TransportErrorClass's job; this rule fires when the
failures concentrate on a host, which points at that host's guest resolver
(**unbound** on the bridge gateway, role `unbound`) or its upstream path, not
at any one app.

## First checks (on the named host)

1. Is unbound alive and answering on the gateway address?
   ```bash
   systemctl status unbound --no-pager | head -5
   journalctl -u unbound --since "-30m" --no-pager | tail -20
   python3 /usr/local/libexec/unbound/dns_probe.py <fc_bridge_ip> ubuntu.com
   ```
   (Many hosts have no `dig`; the probe script ships with the role.
   `unbound-checkconf` validates the rendered config.)
2. Can the host itself reach its upstreams? With `unbound_forwarders` set,
   probe each of them; without, unbound recurses from the root servers, so
   check the host's outbound UDP/TCP 53.
   ```bash
   python3 /usr/local/libexec/unbound/dns_probe.py <forwarder> ubuntu.com
   ```
3. Is the bridge listener bound? `ss -lunp | grep :53` should show unbound
   on the bridge IP (and systemd-resolved only on loopback). If unbound is
   crash-looping, its journal says why; re-run the Ansible role to reconcile.

## Project names (`<project>.internal`)

The host agent keeps `<project>.internal` pointed at the project's running
VMs through unbound's control socket. If only those names fail:

```bash
unbound-control -s /run/unbound.ctl list_local_data | grep '\.internal'
```

They come back on the host agent's next tick after an unbound restart. If
they stay missing, check the host agent's log for `InternalDns`.

## Fix paths

- **Restart unbound**: it is agent-restartable (managed service, at most 2/h)
  via an approved proposal. Guests ride unbound's serve-expired cache through
  a restart, so restarts are cheap. Prefer this when the journal shows a wedge
  rather than a config error.
- **Config wrong**: `ansible-playbook infrastructure/playbooks/site.yml
  --tags unbound --limit <host>` reconciles config and service. Never edit
  `/etc/unbound/unbound.conf` by hand: the next role run overwrites it.
- **Upstreams down**: with forwarders set, unbound `forward-first` recurses
  from the roots when they time out, so sustained failures with a healthy
  unbound point at the host's egress, not at DNS config.

## Not this

- **One service** failing to resolve while others on the host are fine:
  that service's image or config (TransportErrorClass finding, same window).
  Test resolution *as the app user* inside the guest: root resolving fine
  proves nothing (a guest `/etc/resolv.conf` that is not world-readable
  breaks only non-root lookups).
- **AAAA-less external names in BEAM code** (`:nxdomain` on inet6): OTP has
  no inet6→inet fallback, and the resolver is answering correctly. Host
  concentration does not show there.
