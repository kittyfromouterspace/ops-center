# Host Storage Pressure

## Symptom

`host_storage_pressure` (notify tier) fired for a host. From the B-434
`host_facts` feed — the per-dataset / per-pool / snapshot detail the aggregate
`disk_high` rule can't see. One of:

- **meili_full** — the meili dataset mount (`/var/lib/meilisearch`) is ≥90%
  (critical ≥97%). meili degrades / can ENOSPC on an index flush before the
  pool's overall % looks bad.
- **pool_full** — the worst zpool capacity is ≥90% (critical ≥95%).
- **snapshot_bloat** — `meili_usedbysnapshots_bytes` ≥150 GiB **and** the worst
  pool ≥60%: stale ZFS transport snapshots accumulating (the 2026-06-29 215 GB
  leak class — the meili transport not pruning after activation). The capacity
  gate was added in B-860: snapshot bytes alone are not a fault, because a build
  box legitimately holds several bases as its rollback budget. Without the gate
  it warned hourly about server7 sitting at 43% with 638 GB free, and would have
  stayed silent on a small host at 95%.

## Diagnose (query first, no SSH needed for the numbers)

```
# MCP: the full per-host detail
host_facts(filter: {field: server_name, operator: eq, value: "<server>"})
```

The `meili` section gives `snapshot_count` + `usedbysnapshots_bytes` + the active
`newest_hwm`; `datasets` gives per-dataset `available` / `usedbysnapshots`;
`mounts` gives per-mount `df`.

## Remediation

### snapshot_bloat

**On the BUILD box, check for a stuck RECEIVER first — do not start by
destroying bases.** The builder cannot prune a base that a serving host is still
pinned on, so bloat here is usually a *symptom* of a receiver that has stopped
receiving, not a builder fault. Destroying a pinned base breaks the incremental
chain and forces a full reseed, which is strictly worse than the problem.

```
# MCP — is a serving host behind?
meili_ship_lag alerts, or: index_state / host_facts → compare each serving
host's meili_recv_newest_hwm against the build host's meili.newest_hwm
```

If a receiver is behind, fix **that host's** free space and let the next
transport cycle run; the builder prunes itself. Full chain + recovery in
`meili-auto-sync.md` → "Alert: `meili_ship_lag`". Verified 2026-07-31: freeing
134 GB on the receiver took the builder from 165 → 64 GiB of snapshots and 69% →
32% pool with **no manual destroy at all**.

Only once every receiver is current is leftover bloat a genuine prune failure:

```bash
zfs list -t snapshot -o name,used,creation -s creation | grep '@meili-'
# Verify nothing depends on a snapshot before destroying it (empty = safe):
zfs get -H -o name,value origin | grep -v '	-' | grep meili
# Destroy stale ones, KEEP the newest (the active incremental-send base):
zfs destroy <pool>/meili@meili-<old-hwm>
```

Keep the newest `@meili-<hwm>` (it's the `send -i` base for the next transport)
and any snapshot that is a clone `origin`.

**Reclaim is NOT instant.** ZFS frees large datasets asynchronously, so
`zfs list` / `zpool list` capacity lags a big `rm` or `destroy` — seen twice on
2026-07-31, once looking like the delete had silently failed. Check
`zpool get freeing <pool>` and re-read after it reaches 0.

### meili_full / pool_full

- Clear snapshot bloat first (above) — often that alone resolves it.
- pool_full: check for orphaned golden zvols / reservation exhaustion (B-204):
  `Fusebox.Zfs.gc_goldens/1`, and `zfs get available <pool>` (allocatable-after
  -reservations). A pool with non-trivial `free` but `available`→0 is reservation
  exhaustion, not real fullness.
- If genuinely full after GC, grow the dataset / pool or migrate load.

## Escalation

If `meili_mount_pct` is critical (≥97%) and climbing, it will become a
`disk_high` page when the pool follows — act on the snapshot/GC path now rather
than waiting.
