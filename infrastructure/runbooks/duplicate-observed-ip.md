# Duplicate observed_ip (fc-bridge IP collision)

**Symptom:** Two replicas report the **same `observed_ip` on the same server**.
The alert names the server, the IP, and the colliding VMs — by project when they
differ, by placement when they are two placements of ONE project:

```
IP collision on server1: 172.20.1.11 is claimed by 2 VMs (projects: blog, build_agent)
IP collision on server7: 172.20.7.44 is claimed by 2 VMs (example_app placements: build, parse)
```

Two VMs sharing one fc-bridge IP on a host is never correct. They fight over the
host's ARP/neighbor entry, so the host misdelivers packets between them: the
victim's Erlang distribution and HTTP traffic intermittently land on the wrong
VM. This is exactly the 2026-06-03 build-pipeline outage — blog was placed onto
`build_agent`'s static `.11`, and build_agent flapped `nodedown`/`timeout` for
hours while the control plane showed two healthy replicas.

`observed_ip` is written only by `Fusebox.HeartbeatPump` from kernel truth
(manifest §1.4), so a duplicate here is a duplicate in reality, not a cache
artifact.

## Likely Causes

1. **Pool overlaps a static IP (the root B-079 case).** A project's
   `ServerNetworkPool` /29 range contains another project's static `vm_ip`
   (`build_agent` `.11`, `ops_center` `.12`). `NetworkPool` now reserves static
   IPs at derive time, so a *fresh* deploy can't recreate this — but a stale
   pool row whose range still overlaps will still produce a derived IP only by
   excluding the reserved address. If you see this, the pool is mis-based.
2. **Half-reaped swap.** The old VM wasn't stopped (`:swap_reap_old` stuck) and a
   new VM took an IP the old one still answers for. Check `swap_attempts`.
3. **Manual placement.** A `fusebox-ctl` start or a hand-edited env file put a VM
   at an IP another project owns.
4. **Co-located placements (B-1437).** Two placements of ONE project on one host
   — e.g. example_app `build` + `parse` on server7. The allocator used to guarantee
   distinct addresses only *within a single call*, but placements are actuated in
   separate calls minutes apart, so the second one re-derived where its sibling
   *would* be rather than reading where it *is*, and excluded a phantom. Fixed:
   `NetworkPool.held_placement_ips/3` pins each placement to its observed address.
   A collision of this shape appearing on a build AFTER 2026-09-08 means the pin
   is being defeated — check whether both rows really carry distinct
   `placement_name`s, and whether the held address is inside the pool range
   (an out-of-pool address is deliberately not honoured).

## Diagnostic Commands

Run the DB reads on a PG host (server4 `203.0.113.14`). The control-plane DB is
named `ops_center` — NOT `ops_center_prod` — and is not reachable through the
`run_project_query` MCP tool, which excludes ops_center by design.

```bash
# Who reports this IP? Include placement_name — for a same-project collision it
# is the ONLY thing that tells the two rows apart.
ssh -p 22 root@203.0.113.14 \
  "sudo -u postgres psql -d ops_center -x -c \
    \"SELECT p.slug, s.name, rs.placement_name, rs.observed_ip, rs.vm_name, \
             rs.health, rs.last_heartbeat_at \
      FROM replica_states rs \
      JOIN projects p ON p.id=rs.project_id \
      JOIN servers s ON s.id=rs.server_id \
      WHERE rs.observed_ip='<ip>';\""

# What is actually running on the host (kernel truth) — the ONLY authority here.
ssh -p 22 root@<host-ip> "fusebox-ctl list"

# Does any project's pool range cover this IP?
ssh -p 22 root@203.0.113.14 \
  "sudo -u postgres psql -d ops_center -c \
    \"SELECT p.slug, s.name, snp.base_ip, snp.pool_size \
      FROM server_network_pools snp \
      JOIN projects p ON p.id=snp.project_id \
      JOIN servers s ON s.id=snp.server_id;\""
```

Kernel truth is also available fleet-wide without SSH via the `running_vms` MCP
tool, which reports every `firecracker --id` process with its IP.

## Remediation

1. **Stop the VM that should not own the IP** (the one whose project's pool/static
   placement does not include it) via the `/drift` operator escape hatch
   (Stop VM) or `fusebox-ctl stop <vm>`. This clears the collision immediately.
2. **Fix the pool** if cause 1: re-base the offending project's
   `ServerNetworkPool` so its /29 range does not contain any static `vm_ip`. The
   `mix ops_center.network_pools.backfill` task now skips reserved blocks when
   carving; for an existing overlapping pool, update the `base_ip` to the next
   clean block and recycle the project's VMs so they pick a clean derived IP.
3. **Half-reaped swap (cause 2):** abandon the stuck swap from `/drift`; the
   `OrphanVmReaper` stops the orphan, or stop it directly.
4. **Co-located placements (cause 4):** stop the LATER placement in name order
   (`default` sorts first, then alphabetically — so of `build`/`parse`, stop
   `parse`) and let the reconciler recreate it. The allocator now pins the
   earlier sibling to the address it holds and moves the later one off, so the
   recreate lands on a clean IP. This works whether or not the stale
   `ReplicaState` row survives. Do NOT hand-start the VM with an explicit
   `--ip`: that strips its baked per-placement env (`MEILISEARCH_SERVERS`,
   `RELEASE_DISTRIBUTION`, `SIDECAR_MOUNT`), which is worse than the collision.
   Verify with `fusebox-ctl list` on the host, not `deployment_status` — a
   same-project collision reports both replicas converged and healthy.

## Notes

- Backlog: [B-079](../../docs/backlog/B-079-ip-allocator-reserve-static-ips.md),
  B-1437 (co-located placements; the queue is in the DB, reachable over MCP).
- Rule: `OpsCenter.Monitoring.Rules.DuplicateObservedIp`. Cross-project
  (`MonitoringTick`, 1-min cadence). Shadow period ended 2026-06-10; it pages.
- **The rule fires per REPLICA, not per project** (B-1437). It used to require
  more than one distinct *project* in a `(server, ip)` group, which was correct
  pre-B-409 — a project then had at most one VM per server. Co-located
  placements made two VMs of one project on one host normal, and that exclusion
  went silent through the whole 2026-09-08 server7 outage. If you are widening
  or narrowing this rule, note that the `ReplicaState` identity is
  `(project, server, placement_name)`, so two rows in one group are always two
  real VMs.
- Structural prevention is `NetworkPool` reserving every project's static
  `vm_ip`; this rule is the detector for the residual cases the allocator can't
  prevent (manual placement, stale pool, half-reaped swap). Manifest §1.6.
```
