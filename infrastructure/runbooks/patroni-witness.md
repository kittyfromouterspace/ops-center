# Patroni Raft witness → no-failover replica (B-098 layer-2 → B-119)

> **⚠ UPDATE 2026-06-10 (B-119 Part B): `server3` is no longer a raft-only
> witness — it is now a full no-failover PostgreSQL replica.** It is still the
> 3rd raft voter (everything below about quorum mechanics still applies), but it
> now also runs PostgreSQL 16 as a `nofailover`+`nosync`+`noloadbalance` hot
> standby: a quorum vote **and** a hot standby **and** an off-host copy of the
> data, that **never becomes primary** (it is a 3.7 GB box).
>
> **What changed vs the original witness:**
> - Service is now `patroni.service` (full daemon, runs as `postgres`), **not**
>   `patroni-raft-witness.service` (disabled+retired). Config: `/etc/patroni/patroni.yml`.
> - `patronictl list` now shows **server3** as `Replica / streaming` (tagged
>   `nofailover`/`nosync`/`noloadbalance`).
> - SSH is on **22** (B-119 Part A), not 22. Firewall now also allows `5432`+`8008`.
> - Provision with **`playbooks/setup-patroni-replica.yml`** (staged) + the manual
>   cutover below — *not* `setup-patroni-witness.yml` (that one is now superseded
>   for server3; re-running it would clobber the sentinel firewall and stop PG).
> - Memory is sized for the small box via **local** `postgresql.parameters` overrides
>   (`shared_buffers 512MB`, …); the consistency-required params (`max_connections`
>   etc.) are inherited from the DCS — required for a hot standby.
>
> **⚠ Collation hazard before any EMERGENCY PROMOTION of server3 ([[B-146]]):**
> server3 runs glibc 2.43 (Ubuntu 26.04) while the DBs were created under glibc
> 2.39 (the 24.04 primaries) — every connection logs a *collation version
> mismatch*. Harmless while it is `noloadbalance`/`nofailover` (WAL replay is
> byte-level, no text is sorted on server3). **But** if you ever manually promote
> server3 to serve traffic (last-copy disaster), text/range index scans can return
> wrong results until rebuilt — `REINDEX DATABASE <db>;` (or reindex the text
> indexes) on each database **before** directing any client at it.
>
> **Cutover (witness → replica), quorum-verified — how it was done / how to redo:**
> ```bash
> # 0. PREP on the servers (reversible): open 5432+8008 from 10.80.3.1 (nft add
> #    rule, no flush) and add 10.80.3.1 to the DCS pg_hba (REST PATCH = reload).
> #    Both are now in the Ansible templates (nftables.conf.j2, patroni.yml.j2).
> # 1. Stage server3 (installs PG16, drops auto-cluster, renders member config):
> ansible-playbook -i inventories/witness/hosts.yml playbooks/setup-patroni-replica.yml
> # 2. CUTOVER on server3 (watch `patronictl list` on a server between steps):
> ssh -p22 root@203.0.113.13 '
>   systemctl stop patroni-raft-witness && systemctl disable patroni-raft-witness
>   rm -rf /var/lib/patroni/raft/*          # rejoin raft fresh as a full node
>   chown -R postgres:postgres /var/lib/patroni
>   systemctl enable --now patroni'         # → pg_basebackup from leader → streaming
> # 3. Verify: patronictl list → server3 Replica/streaming, lag 0; pg_stat_replication
> #    on the leader shows 10.80.3.1 streaming async.
> ```
> **Rollback** (if the replica misbehaves): `ssh -p22 root@203.0.113.13
> 'systemctl disable --now patroni; systemctl enable --now patroni-raft-witness'`
> — server3 reverts to a raft-only voter; the 2 core servers keep 2/2 quorum
> throughout (B-098 layer-1 timeouts cover the swap).



The `ops_infra` Patroni cluster uses Patroni's **built-in Raft** (`pysyncobj`) as
its DCS. With only the two core servers it was a **2-node ring with no quorum
tolerance**: holding the leader lock required *both* members every heartbeat, so
a transient CPU/network spike on one host (2026-06-06: the B-097 fusebox restart
storm) delayed the heartbeat and the leader **self-demoted** → ~13s read-only
window → ops-center 500s. Layer-1 (widened DCS timeouts, see `host-services.md`)
buys jitter *headroom*; it cannot make a 2-node ring survive losing a member.

**Layer-2 adds a third voter** — `server3` (`10.80.3.1`), a `patroni_raft_controller`
process with **no PostgreSQL**. The ring is now 3 members, quorum = 2, so any one
member (or its link) can drop and the leader keeps its lock and stays writable.

## Topology

| | |
|---|---|
| Host | `server3` — public `203.0.113.13`, WireGuard `10.80.3.1` |
| Service | `patroni-raft-witness.service` → `/usr/local/bin/patroni_raft_controller /etc/patroni/witness.yml` |
| Raft port | `5010/tcp` over WireGuard (witness ↔ both servers) |
| Scope | `ops_infra` (must match the servers) |
| PostgreSQL | **none** — witness is a vote only |

The witness shares the WireGuard mesh (`10.80.0.0/16`) and a minimal nftables
firewall (SSH, WireGuard, raft-5010-from-servers, ICMP; everything else dropped).

> **⚠ Failure-domain caveat.** `server3` currently sits ~1 ms from `server2`
> (same the hosting provider region) and ~25 ms from `server1`. It is a separate *host* failure
> domain — which fixes the incident class (host load / host death / link blip) —
> but **not a separate geographic domain**: a region outage that takes `server2`
> would also take the witness, dropping quorum. For region-failure tolerance the
> witness should be moved to a third region. Tracked as a known limitation.

## Verify membership + quorum

From any node (the witness has no REST API; query Raft directly):

```bash
ssh -p22 root@203.0.113.13 'python3 - <<PY
from pysyncobj.utility import TcpUtility
u=TcpUtility(password=None)
for a in ["10.80.1.1:5010","10.80.2.1:5010","10.80.3.1:5010"]:
    s=dict(u.executeCommand(a,["status"]))
    print(a,"leader=",s["leader"],"quorum=",s["has_quorum"],"partners=",s["partner_nodes_count"])
PY'
```

Healthy = all three reachable, `partner_nodes_count = 2` on each, consistent
`leader`, `has_quorum=True`. `partner_node_status_server_<addr>` of `2` means that
peer is connected; `0` means down.

`patronictl -c /etc/patroni/patroni.yml list` now shows **all three** members
(server3 as `Replica/streaming` since B-119 Part B). The **Raft (DCS) leader** can
float to any member; it is independent of the **Postgres primary**. Only the
Postgres primary serves writes, and server3 (`nofailover`) is never elected primary.

## Verify quorum tolerance (acceptance test)

Losing one member must NOT take the leader read-only:

```bash
# Stop a member (witness, or `systemctl stop patroni` on the replica).
# Then confirm the leader still has quorum and is writable:
ssh -p22 root@<leader> 'python3 -c "from pysyncobj.utility import TcpUtility as T; \
  print(dict(T(None).executeCommand(\"10.80.2.1:5010\",[\"status\"]))[\"has_quorum\"])"'
ssh -p22 root@<leader> 'sudo -u postgres psql -tAc "select not pg_is_in_recovery()"'   # must be t
# Restart the stopped member; confirm it rejoins (patronictl list → streaming).
```

Validated 2026-06-08: stopping the witness (→ 2/3) and stopping `server1`'s
Patroni (→ leader holds quorum via the witness) both left the leader writable;
both members rejoined cleanly.

## Provision / rebuild

Reproducible (B-098 acceptance: Ansible, not hand-edits):

```bash
ansible-playbook -i inventories/witness/hosts.yml playbooks/setup-patroni-witness.yml
```

First run generates the witness WireGuard keypair on-box and **prints its public
key**. Put that key in `group_vars/all.yml` → `patroni_witnesses[].public_key`,
then run the **servers'** `wireguard` + `nftables` + `patroni` roles so the two
core servers peer the witness and list it in raft `partner_addrs`. The server-side
templates are inert when `patroni_witnesses` is empty, so they never disturb a
witness-less cluster.

> The witness WG **private** key lives only on the box (`/etc/wireguard/privatekey`),
> not in vault — a witness is disposable. To rebuild on a fresh host, re-run the
> playbook and re-register the new public key as above.

## Troubleshooting

- **Witness down** (`systemctl status patroni-raft-witness`): the cluster falls
  back to 2-node fragility (layer-1 timeouts still protect against jitter, but a
  member loss can demote again). Restart it; check `journalctl -u patroni-raft-witness`.
- **Witness can't join** (`partner_nodes_count` < 2 on the servers): check raft
  reachability — `nc -z 10.80.1.1 5010` / `10.80.2.1 5010` from the witness, and
  that the servers' nftables 5010 set includes `10.80.3.1`
  (`nft list ruleset | grep 5010`). Confirm WireGuard handshakes (`wg show wg0`).
- **Version skew**: all members must run the same `pysyncobj` (the raft wire
  protocol). Confirmed compatible at `pysyncobj 0.3.15` (2026-06-08). A future
  `pip` upgrade on one side only could break the ring — upgrade in lockstep.
- **Scope mismatch**: `witness.yml` `scope` must equal the servers' `patroni_scope`
  (`ops_infra`), or the witness forms its own empty cluster and never joins.
