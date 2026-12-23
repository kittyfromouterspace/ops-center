# 04 — Network Architecture

This is the contract for what the network looks like in production. The full design narrative lives in `docs/network-perfect-world.md`; the historical "why this design" analysis lives in `docs/network-analysis.md`. This file is the *agent-facing* contract: what holds, what is forbidden, what migration state we're in.

---

## Topology (target state, post-2026-05-23)

```
                ┌───────────────────────┐         ┌───────────────────────┐
                │      server1          │  wg0    │      server2          │
                │ (203.0.113.11)        │◄───────►│ (203.0.113.12)       │
                │  WG: 10.80.1.1/16    │ enc.    │  WG: 10.80.2.1/16    │
                │  ext: enp0s31f6       │         │  ext: enp0s31f6       │
                └────────┬──────────────┘         └────────┬──────────────┘
                         │                                 │
                  ┌──────┴───────┐                  ┌──────┴───────┐
                  │  fc-bridge   │                  │  fc-bridge   │
                  │ 172.20.1  │                  │ 172.20.2  │
                  │   .0/24      │                  │   .0/24      │
                  └──┬─┬─┬─┬─────┘                  └──┬─┬─┬─┬─────┘
                     │ │ │ │                           │ │ │ │
                  ...VMs (taps t-<slug>-<hex>)...  ...VMs (taps t-<slug>-<hex>)...
```

**Three layers, in order of trust:**

1. **WireGuard mesh (`wg0`)** — encrypted L3 tunnel between bare-metal hosts. Carries Fusebox cluster traffic (BEAM distribution), OpsCenter ↔ Fusebox RPC, and cross-server VM traffic. AllowedIPs include the remote fc-bridge subnet so cross-server VM reachability is transparent.
2. **fc-bridge** (per-server `/24`) — Firecracker bridge with one tap per VM. Cross-host traffic routes via `wg0`. **HAProxy backends use fc-bridge IPs.**
3. **Per-project VXLAN (legacy, retiring)** — `br-<slug>` + `vx-<slug>`, VNI = `network_id`, subnet `10.10.<id>.0/24`. Retired for tenant projects 2026-05-23. ops_center remains pending a small EnvBuilder special-case.

---

## N1. WireGuard is the only encrypted inter-host path

**Contract:**
- `wg0` is the only inter-host network. No public-IP-to-public-IP traffic between bare-metal hosts.
- Per-peer keys; no anonymous handshake.
- Peer endpoints declared in `<inventory>/group_vars/all.yml`. Adding a peer = updating the inventory + running `setup-cluster-networks.yml`.
- AllowedIPs route the remote fc-bridge subnet so VM-to-VM cross-host traffic uses wg0 transparently.

**Forbidden:**
- Direct cross-host TCP via the public interface (`enp0s31f6`).
- A second VPN technology alongside WireGuard.

---

## N2. fc-bridge is the canonical VM L2

Every VM has exactly one tap on `fc-bridge`:
- server1: `172.20.1.0/24`, fc-bridge IP `172.20.1.1`
- server2: `172.20.2.0/24`, fc-bridge IP `172.20.2.1`

**IP allocation:**
- Hash-derived `/29` pool from `OpsCenter.Domain.NetworkPool.resolve_ip(project_id, server_id, artifact_hash)`.
- Reserved IPs (per server): `.1` = host, `.11` = build VM (server1 only), `.12` = static (legacy ops_center watchdog).
- Hash-derived range: `.20`–`.254`.

**Contract:**
- HAProxy backends use fc-bridge IPs (NOT VXLAN IPs). Cross-server backends use the peer's fc-bridge IP routed via wg0.
- VM-to-VM same-host traffic stays on fc-bridge L2.
- VM-to-VM cross-host traffic routes via wg0 (AllowedIPs).
- VM-to-host services (PgBouncer at `:6432`, VictoriaLogs at `:9428`) bind on the fc-bridge IP (`172.20.N.1`) and are reachable from VMs at that address.

**Forbidden:**
- A VM with no fc-bridge tap.
- Two VMs claiming the same IP (the pool allocator prevents this; double-check on conflict).
- Routing HAProxy through VXLAN (caused the AppC RST-after-SYN-ACK bug; root cause documented in `docs/network-analysis.md`).

---

## N3. Per-project VXLAN is being retired

**Migration state (as of 2026-05-23):**

| Project | Status |
|---|---|
| blog | Retired |
| example_app | Retired |
| third_app | Retired |
| ops_center | **Pending** — needs EnvBuilder special-case for watchdog's static IP (manifest §5.1 #29) |

**Replacement:** when `project.network_id` is nil, `EnvBuilder.cluster_map/3` derives `RELEASE_NODE` and `CLUSTER_NODES` from fc-bridge pool IPs (commit `f6654cc`). Cross-server BEAM distribution rides the same `wg0` path HAProxy backends already use.

**Procedure to retire a project's VXLAN:**
1. Flip `Project.network_id = nil` in OpsCenter.
2. Recycle the project's VMs (the new env emits fc-bridge cluster_nodes).
3. Confirm bridge has only `vx-<slug>` attached (no `c-<slug>-*` cluster taps).
4. Run `ansible-playbook playbooks/retire-project-vxlan.yml -e slug=<name>`.
5. Verify on `/drift` that cross-server cluster forms via fc-bridge IPs.

**Forbidden:**
- Adding a new per-project VXLAN. The design no longer requires it.
- Hand-removing `br-<slug>` / `vx-<slug>` without running the retire playbook (it removes the systemd-networkd files, otherwise networkd recreates the bridge on next reload).

---

## N4. nftables is canonical; no UFW; no br_netfilter

**Required:**
- nftables in the `inet` family. Role: `infrastructure/roles/nftables/`.
- `br_netfilter` module BLACKLISTED in `/etc/modprobe.d/blacklist-br_netfilter.conf`. Bridged frames bypass iptables/nftables entirely. (Reason: 2026-05-22 outage when `modprobe -r br_netfilter` caused systemd-networkd to react to the netlink storm by tearing down every bridge.)
- `host-network-params` role owns sysctl + bridge module load — split out of nftables 2026-05-23 so firewall changes can't reach the data plane.
- systemd-networkd pinned with `ManageForeignRoutes=no` (and friends) so it doesn't react to Fusebox-managed link state.
- `RequiredForOnline=no` on every bridge `.network` so transient no-carrier doesn't escalate.

**Forbidden:**
- `firewall` role (deleted 2026-05-21; it installed UFW).
- `bridge-nf-call-iptables = 1` sysctl.
- Loading `br_netfilter` (blacklist enforces).
- Hand-edited `nft` rules on production. Edits go through the role.

**Contract — the `input` chain (`policy drop`) must accept every overlay/underlay
path the cluster depends on, or it dies silently.** This chain has bitten us twice
now; both are the same shape (a needed flow matches no rule → `policy drop`):
- *Hairpin* (2026-06-03): VMs dialing their own host's public HAProxy IP needed
  `iif "fc-bridge" … tcp dport { 80, 443 }` (see N7 / the hairpin note below).
- *Per-project VXLAN underlay* (2026-06-06): cross-server BEAM distribution between a
  project's replicas is carried by VXLAN UDP/4789 between the two hosts' WireGuard
  IPs. Decapsulated off WireGuard, those packets arrive on `wg0` addressed to **this
  host's own `10.80.X.1`**, so they hit `input` (NOT `forward`). The rule
  `ip saddr { 10.80.1.1, 10.80.2.1 } udp dport 4789 accept` is **required**;
  without it, `policy drop` silently kills all cross-server per-project clustering.
  This is what left ops_center's two replicas un-clustered → `Oban.Peers.Global`
  split-brain (both nodes leader, duplicate Cron) — latent until B-088 (2026-06-05)
  made Oban leadership depend on distribution. The inner BEAM frames (`4369`,
  `9200-9210`) are pure L2-bridged on `br-<slug>` and never reach nft; only the
  underlay does. Note: this is a **bridge until `br-ops-center` is retired** (N3) —
  ops_center is the last project on a VXLAN; once it clusters over fc-bridge/wg0 like
  the others, the 4789 path is moot for the overlay (the rule stays as the contract
  for any VXLAN that exists).

---

## N5. DNAT for VM services

VM-to-host services that bind on the fc-bridge IP (`172.20.N.1`) are reachable from VMs at that address. **No DNAT is required for that.**

DNAT is required for **cross-server** access:
- Pattern: `WG_IP:dnat_port → fc-bridge_VM_IP:port`
- Declared in `firewall_dnat_rules` in `hosts.yml`.
- Applied via the `nftables` role.
- Used for HAProxy peer-backend health checks across the wg0 tunnel.

**Forbidden:**
- DNAT to `127.0.0.1` (the 2026-05-18 blog.example.org VictoriaLogs trap). VL listens on `wireguard_ip:9428`, not `127.0.0.1:9428`.
- DNAT rules added by hand on production. Edit `hosts.yml`, run the role.

---

## N6. systemd-networkd owns links; Fusebox owns taps

**Declared via Ansible + systemd-networkd:**
- `wg0` netdev + network
- `fc-bridge` netdev + network
- per-server VXLAN bridges (the remaining `br-ops-center` for now)

**Owned by Fusebox at runtime:**
- VM tap creation (`t-<slug>-<hex>`)
- Tap-to-bridge attachment
- (Legacy) cluster tap (`c-<slug>-<hex>`) + bridge FDB entries

**Critical contract:**
- networkd has `ManageForeignRoutes=no`, `ManageForeignRoutingPolicyRules=no`, `ManageForeignNextHops=no` (drop-in at `/etc/systemd/networkd.conf.d/10-keep-bridges.conf`).
- networkd has `RequiredForOnline=no` on every bridge `.network` so a tap detach doesn't trigger systemd-networkd "fix it" behaviour.

**Forbidden:**
- `systemctl restart systemd-networkd` on a production host without confirming impact.
- `systemctl restart firecracker-network.service` — its `ExecStop` deletes `fc-bridge`. Every VM tap becomes `NO MASTER` until rescued by `recover-vm-taps.yml`.
- Editing a `.network` or `.netdev` file by hand.

---

## N7. Stale interface hygiene

Dozens of `NO-CARRIER` taps from old VMs accumulate over time. They pollute `ip link`, ARP tables, and the orphan-tap sweeper's view.

**Required:**
- The 5-min orphan-tap sweep (Fusebox) deletes `NO-CARRIER` taps that no live VM claims. Uses kernel truth + recovery.json cross-check.
- On any change to the sweep logic, ensure the bail-out guard (manifest §5.1, B.6 from onboarding) is preserved: if any alive VM has `cluster_bridge` set but no `cluster_tap` reported, abort the sweep.

**Forbidden:**
- Manual `ip link del` of taps on production. The sweeper handles it.
- Disabling the sweep "until we figure out the bug." Fix the bug; the sweep stays on.

---

## N8. HAProxy is the public edge

- Listens on `:80` (redirect) and `:443` (TLS) on both hosts.
- Per-domain ACLs.
- Backend pool = fc-bridge IPs of all replicas, both servers (cross-server uses wg0 via DNAT or AllowedIPs).
- Config written by Fusebox into `/etc/haproxy/services.d/<project>-*.cfg`.
- HAProxy loads `/etc/haproxy/haproxy.cfg`, which Fusebox assembles from the role's `haproxy-base.cfg` and `services.d/` (`Fusebox.HAProxy.assemble_and_reload`), then reloads gracefully (no connection drops). Outside Fusebox, reload with `/usr/local/sbin/haproxy-reassemble` (the role's handler and the certbot hook do): a plain `systemctl reload haproxy` reloads a stale assembled file, so a base change does not go live and server addresses Fusebox changed since go back (B-5194).

**Required:**
- HAProxy config changes go through `Fusebox.HAProxy.register_service/1` (via `HAProxyDeriver`), NOT hand-edits.
- `HAProxyDeriver` runs in `:authoritative` mode by default — the deriver is the steady-state writer.
- Operator escape via `HAPROXY_DERIVER_MODE=shadow` in fusebox env (for incident triage).
- **Exactly one** HAProxy master may be bound to `:80`/`:443`, and it MUST be the systemd-managed unit. Verify with `ss -tlnp 'sport = :443'` — a second listener (e.g. a stray `haproxy -sf`) silently serves a different config via `SO_REUSEPORT` and produces intermittent 503. (2026-06-03)
- **Sanctioned second instance (B-596):** `pg_replica_proxy` (systemd unit `pg-replica-proxy.service`, `-f /etc/haproxy/pg-replica-proxy.cfg`) is a *separate*, allowed HAProxy master binding the Postgres read-replica endpoint on the fc-bridge `:6433` — it never touches `:80`/`:443`. The single-instance contract above is about the **serving edge**; the `HaproxyRogueInstance` rule excludes any master whose cmdline references `pg-replica-proxy` from its count. `build_host_proxy` (server6) is different again — it reuses the *standard* `haproxy.service`, so it is still one master there.
- **Hairpin reachability:** tenant apps dial the *public* HAProxy URL `https://ops-center.example.com` (`EnvBuilder.platform_urls_map` — `OPS_CENTER_URL`, `VM_CALLBACK_URL`, `HEARTBEAT_ENDPOINT`) for boot-secret bootstrap, heartbeats, and callbacks. DNS round-robins to both hosts' public IPs, so a VM is regularly handed **its own host's** public IP. The `inet filter` input chain MUST therefore accept `iif "fc-bridge" … tcp dport { 80, 443 }` — without it the SYN matches no rule and hits `policy drop`, and `ops_center_runtime`'s `:httpc` (first-resolved-IP only, no fall-through) crash-loops. The rule lives in `roles/nftables/templates/nftables.conf.j2`. (2026-06-03)

**Forbidden:**
- Hand-edits to `/etc/haproxy/services.d/`. The auto-mode classifier will refuse.
- Restarting (vs reloading) HAProxy — drops in-flight connections.
- A manual `haproxy -sf … -f haproxy.cfg` during triage — it starts a process *outside* systemd that outlives the incident and shadows the real edge (2026-06-03). Use `/usr/local/sbin/haproxy-reassemble` (or `Fusebox.HAProxy.assemble_and_reload/0`).

---

## N9. The bare-metal interface is `enp0s31f6`, not `eth0`

the hosting provider servers use a predictable interface name. Every Ansible variable + every nftables rule MUST reference `enp0s31f6`.

A change to `eth0` (or `eno1`, or any other guess) will silently apply nothing.

---

## N10. Two networks meet at a host, not in a VM

The host is the only place where `wg0`, `fc-bridge`, and the public interface coexist. VMs see only their tap.

**Implications:**
- Routing decisions happen on the host.
- nftables MASQUERADE / DNAT rules live on the host.
- The host is the only thing that needs to know about WireGuard.
- A tenant VM has zero awareness of the cluster overlay.

This isolation is intentional. A compromised tenant VM cannot reroute peer traffic.

---

## Maintenance commands

```bash
# Verify both hosts agree on the network topology
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    'echo "--- $(hostname) ---"; ip -br link | grep -E "^(wg0|fc-bridge|br-)"; \
     echo; nft list table inet filter | head -20'
done

# Re-apply the network roles after editing inventory
cd infrastructure && ansible-playbook playbooks/setup-cluster-networks.yml --limit servers

# Re-apply nftables + host-network-params (after touching nftables.conf.j2 or sysctl)
cd infrastructure && ansible-playbook playbooks/harden-network.yml --limit servers

# Recover orphaned VM taps after any incident that bounced fc-bridge
cd infrastructure && ansible-playbook playbooks/recover-vm-taps.yml
```

**Never do:**
```bash
# Restart firecracker-network — its ExecStop deletes fc-bridge.
systemctl restart firecracker-network    # DON'T

# Stop systemd-networkd — drops every managed link.
systemctl stop systemd-networkd          # DON'T

# Reload br_netfilter — module is blacklisted for a reason.
modprobe br_netfilter                    # DON'T

# Hand-edit nft rules — they won't survive the next role run.
nft add rule inet filter input ...       # DON'T
```

---

## Pre-design checklist for any network change

- [ ] Which interface does the change affect? (wg0 / fc-bridge / per-project / VM tap)
- [ ] Is the change in `infrastructure/roles/<role>` (declarative)? If not, why?
- [ ] Is the change reboot-safe? Run an actual reboot in staging if possible.
- [ ] Does the change touch `br_netfilter`, `bridge-nf-call-*`, or systemd-networkd defaults? If yes, get a second opinion — these are tripwires.
- [ ] Is there a runbook update? `infrastructure/runbooks/host-services.md` (or `docs/network-perfect-world.md` for topology).
- [ ] Does the change open a new public-internet port? Update [02-security.md](02-security.md) S10 inventory.

If you can't answer all six, hold off and ask.
