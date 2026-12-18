# Public exposure — unexpected port open on a fleet host (B-2723)

An alert of type `unexpected_public_port` means the external port scan (the
`external-portscan.timer` job on the server3 witness) completed a full TCP SYN
scan of a host's public and floating IPs and found a port open that is not in
that host's allowlist. The scan runs from outside the mesh, so this is the
honest external view: the world can connect to that port.

This is a **page-tier security alert**. Treat it as a possible compromise or a
deploy accident until proven otherwise.

## First 10 minutes

1. Read the alert metadata: `ip`, `unexpected_ports`, `allowed_tcp_ports`,
   `host`. The `ip` tells you whether it is the primary address or the floating
   IP (floating = reachable by DNS, higher blast radius).
2. On the named host, find the listener:

       ss -tlnp | grep ':<port>'

   Note the owning PID, user and unit. If `ss` shows NOTHING listening on that
   port, the port may have closed between the scan and now — check
   `journalctl -u external-portscan` on server3 for the scan time and re-check
   with `nmap -sS -p <port> <ip>` from server3 (or wait for the next cycle).
3. Check the process: is it something you recognise? `systemctl status <pid>`,
   `ls -l /proc/<pid>/exe`, `journalctl -u <unit> -n 50`.

## Decide

**Legitimate service that should be public** → widen deliberately:
add the port to the host's `external_portscan_allowed_tcp_ports` in
`infrastructure/inventories/production/hosts.yml` (or the relevant
group_vars) **with a comment saying why**, re-run
`ansible-playbook playbooks/sentinel.yml -l server3 -t external_monitor`, and
confirm the nft input chain actually restricts the port to what you intend
(a broad accept is its own ticket).

**Legitimate service that should NOT be public** → rebind it to loopback or
the fc-bridge/WG address and deploy.

**Unrecognised listener** → possible compromise:
- stop the process (`systemctl kill <pid>` / kill the unit),
- capture evidence first: `cp /proc/<pid>/exe` target, `journalctl` excerpt,
  established connections (`ss -tnp | grep <pid>`),
- follow `runbooks/host-critical-event.md` from "possible compromise" —
  credential rotation, host isolation, incident response.

**Nothing listening, port closed now** → the listener was transient (a test
server, an ephemeral race). The alert ages out on its own (TTL 25 h). If the
same port recurs across cycles, hunt for what opens it — check deploy logs and
`journalctl` around the scan timestamps.

## How the scan works (context for the responder)

- `roles/external_monitor/templates/external-portscan.sh.j2` on server3,
  `nmap -sS -Pn -n -T4 --max-retries 1 --max-rate 1000 --open -p-` per target,
  full 65k-port range, every 6 h.
- Targets: every `core` + `project_nodes` host, primary public IP AND floating
  IP, from `portscan-targets.tsv` (generated from the inventory).
- Allowlists: core hosts `22, 80, 443`; vm2 `22` (per-host override in the
  inventory). UDP is not scanned (open|filtered ambiguity); WireGuard
  reachability is covered by the mesh probes, the HTTP edge by the probe rules.
- The alert ages out via `event_ttl_ms` (25 h) once a full cycle no longer sees
  the port — you do not need to resolve it manually after fixing, but DO
  acknowledge with a reason while investigating.

## Scanner liveness

The scan itself failing silently would be a blind audit. If
`external-portscan` shows failures in the journal on server3 (lock skips are
normal when a cycle overruns; nmap errors are not), check nmap is installed
(`apt install nmap`), the targets file renders, and the internal API token
still works. A recurring scan failure is a ticket, not a shrug — the last
STALE audit sat for seven months (SECURITY_AUDIT.md, server1/2, 2026-04).
