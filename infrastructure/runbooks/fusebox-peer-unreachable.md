# Fusebox Peer Unreachable

**Symptom:** `PeerHealth.snapshot()` reports `:unreachable` for a Fusebox node, and has done continuously for more than 2 minutes.

> **This runbook was rewritten 2026-09-03 (B-1063).** The previous version was
> written against topology that no longer exists — the mgmt VXLAN (`vx-mgmt` /
> `br-mgmt`, retired 2026-05-19), a `peer_health_snapshots` table that was never
> created, and `server1` at 203.0.113.11 (decommissioned 2026-06-17). It would
> have sent an operator to a machine that has not existed for months. It went
> unnoticed because the rule it documents **could never fire**: it tested
> `PeerHealth`'s `checked_at`, which is re-stamped on every probe, so the
> "older than 2 minutes" condition was only satisfiable when the probe itself
> had stopped. The rule now reads `unreachable_since`; this runbook is what an
> operator will actually land on the first time it pages.

## Likely Causes

1. **The whole host is wedged, not just Fusebox.** By far the most common. The
   host still forwards packets and its guest VMs still answer HTTP, but nothing
   on it can accept a new connection or fork a new process. **If SSH to the host
   also fails from every source, stop here and go to
   [`host-silent.md`](host-silent.md)** — this alert is a symptom, not the
   problem.
2. **Host reboot in progress.** `fusebox.service` has not come up yet. Resolves
   itself within ~2 min of boot; the 2-minute threshold already absorbs a clean
   restart.
3. **Fusebox BEAM died.** OOM, segfault, or `heart` not re-execing it.
4. **WireGuard tunnel down.** The Fusebox cluster runs Erlang distribution over
   `wg0` (the mgmt VXLAN was retired 2026-05-19 — cross-host coordination is
   WireGuard plus fc-bridge subnets routed over it).
5. **Erlang cookie or epmd mismatch.** Distribution refuses the connection even
   though TCP connects. Usually follows a partial or hand-rolled deploy.
6. **Firewall.** The nftables ruleset failed to load, so the distribution ports
   are not permitted. Check this specifically after any reboot — a boot-time
   ruleset load failure leaves the host with no firewall at all (B-1063).

## Diagnostic Commands

Run from a healthy peer. `<N>` is the server ordinal — WireGuard address is
`10.80.<N>.1` (`OpsCenter.Topology`, mirrored in the Ansible inventory).

```bash
# 1. FIRST: is this only Fusebox, or is the whole host gone? If ping works but
#    SSH is refused from every source, this is host-silent.md, not this runbook.
ping -c3 10.80.<N>.1
ssh -p 22 root@10.80.<N>.1 hostname

# 2. What does the peer's own fusebox say it is doing?
ssh -p 22 root@10.80.<N>.1 "systemctl status fusebox --no-pager"
ssh -p 22 root@10.80.<N>.1 "journalctl -u fusebox --no-pager -n 40"

# 3. From THIS host, what does the cluster see? A repeating
#    'unable to connect to :"fusebox@10.80.<N>.1"' is the peer-side symptom.
journalctl -t fusebox --since -30min | grep -i 'unable to connect'

# 4. Distribution reachability: epmd port open, and is the node registered?
timeout 3 bash -c 'echo > /dev/tcp/10.80.<N>.1/4369' && echo "epmd reachable"

# 5. WireGuard health (handshake age, not just "interface exists")
wg show | grep -A3 -i 'peer\|handshake'

# 6. Firewall actually loaded on the peer? An empty or tiny ruleset means the
#    boot-time load failed and distribution traffic is unfiltered/unrouted.
ssh -p 22 root@10.80.<N>.1 "systemctl is-active nftables; nft list ruleset | wc -l"

# 7. Peer status as OpsCenter sees it — /drift renders PeerHealth directly.
#    There is no peer_health_snapshots table; the snapshot is in-memory.
#    https://ops-center.example.com/drift
```

## Remediation

Least destructive first.

### Cause 1 — host wedged

Do not restart Fusebox; it will not start, and the attempt will hang. Follow
[`host-silent.md`](host-silent.md).

### Cause 2 — reboot in progress

Wait. If `fusebox.service` is still not active 2 minutes after boot:

```bash
ssh -p 22 root@10.80.<N>.1 "systemctl start fusebox"
```

### Cause 3 — Fusebox BEAM died

```bash
ssh -p 22 root@10.80.<N>.1 "systemctl restart fusebox"
```

Fusebox re-adopts running VMs from `recovery.json` on start (`Fusebox.Autostart`),
so a restart does **not** disturb guests. Confirm afterwards:

```bash
ssh -p 22 root@10.80.<N>.1 "fusebox-ctl list"
```

### Cause 4 — WireGuard down

```bash
ssh -p 22 root@10.80.<N>.1 "systemctl restart wg-quick@wg0"
```

If the interface is up but has no route, re-run the mesh play rather than adding
routes by hand — `wg syncconf` installs no routes, which is its own recurring
trap:

```bash
ansible-playbook -i inventories/production/hosts.yml playbooks/setup-wireguard-mesh.yml --limit <host>
```

### Cause 5 — cookie / epmd mismatch

Confirm the cookie the peer booted with matches the cluster's, then restart
Fusebox on the peer. Do not edit the cookie in place — fix it in the Ansible
role and let the deploy carry it.

### Cause 6 — firewall not loaded

```bash
ssh -p 22 root@10.80.<N>.1 "nft -c -f /etc/nftables.conf && systemctl reset-failed nftables && systemctl start nftables"
```

If it fails to load with "interface does not exist", the ruleset is resolving an
interface index at load time for a device that does not exist that early in
boot. The fix belongs in the `nftables` role (use `iifname`/`oifname`, not
`iif`/`oif`), not in a hand-edit — see B-666 and B-1063.

## Escalation

A single unreachable peer is a **degradation, not an outage**: DNS round-robins
across both serving hosts and each carries every project, so users stay served
by the survivor. Do not rush.

If the peer cannot be restored within ~15 minutes, mark it drained so its guests
quiesce and the operator surface reflects reality — via the `Server.drain`
action, not raw SQL:

```
Server :drain  →  status = :draining  →  heartbeat carries drain: true
               →  guests self-drain heavy Oban queues (B-628/B-639)
```

Note that placement does **not** yet consider `Server.status` (B-629 is not
landed), so draining does not remove the host from HAProxy or stop the
reconciler wanting VMs there. It quiesces queues; it does not take the host out
of rotation. Recovering the host is still the fix.

Remember to set the server back to `:online` once it is healthy — a host left
`:draining` keeps its guests' heavy queues parked indefinitely.
