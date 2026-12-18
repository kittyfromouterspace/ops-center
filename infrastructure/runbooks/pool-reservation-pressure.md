# Runbook: PoolReservationPressure

**Alert:** `PoolReservationPressure` (B-220) — a host's ZFS pool *available*
space (post-`refreservation`) is low: `:warning` < 10 GiB, `:critical` < 3 GiB.

## What it means

Each B-187 golden zvol carries a full `refreservation`. The pool can therefore
run out of **reservable** space while `zpool list` still shows FREE bytes —
host-`/` ENOSPC with a non-empty pool. This is the 2026-06-15 / 2026-06-22
server4 failure class, and it is **invisible to `DiskHigh`** (which reads the
`host_disk_pct` usage ratio, not the reservation-adjusted `available`). This
alert is the only signal that sees it.

The signal source is fusebox: `Fusebox.Zfs.pool_pressure/0` returns the pool's
`available` bytes; the ops_center rule reads it per host each minute over the
Fusebox RPC channel.

## First checks

On the affected host (`ssh ansible@<host>`):

```sh
# Reservation-adjusted available (what the alert reads) vs raw free:
zpool list -o name,size,alloc,free,cap
zfs list -o name,used,avail,refreserv -t volume | sort -k4 -h
```

If `avail` is near zero while `free` is large → reservation exhaustion (this
alert). If both are low → genuine disk fill (use `disk-high.md`).

## Floors that protect the database and the raft journal (B-899, B-2525)

On the compute hosts `rpool` holds PostgreSQL, Patroni's raft journal
(`/var/lib/patroni`, dataset `rpool/var/lib`), `/var/log`, and Meilisearch's
receive base, all on ONE pool. Each critical dataset has a `refreservation`
floor declared in `host_vars/server{4,5}.yml`:

| dataset | floor | why |
|---|---|---|
| `rpool/postgres` | 40G (s5) / 60G (s4) | B-899: PG must not lose a write to a full pool |
| `rpool/var/lib` | 5G | B-2525: the raft journal. On 2026-11-06/07/08 the nightly meili `zfs recv` took rpool's unreserved space to 0, raft journal writes failed, and server5 dropped out of the Patroni DCS |
| `rpool/var/log` | 5G | B-2525: syslog hit ENOSPC in the same windows |

A floor is not a cap. It guarantees that dataset its space; everyone else
shares what's left. So when you see "available" near 0 on `rpool/meili_recvbase`
or the pool root while these floors hold, the database and raft are still safe.
The meili receive is what runs short, and since fusebox B-2525 its headroom gate
measures the meili dataset's own pool (it used to measure the Firecracker pool:
`hot` on server5), so it refuses with a named reason instead.

```bash
zfs list -o name,used,avail,refreservation rpool/postgres rpool/var/lib rpool/var/log rpool/meili_recvbase
# Re-apply ONLY the floors (never the zvol tasks; server5 declares a zvol that
# doesn't exist yet). The overrides replace those two lists for this run:
ansible-playbook playbooks/deploy-zfs.yml --limit server5 --check --diff \
  -e '{"zfs_zvols": [], "zfs_dataset_policies": [{"name": "rpool/var/lib", "properties": {"refreservation": "5G"}}, {"name": "rpool/var/log", "properties": {"refreservation": "5G"}}]}'
```

## Recovery — GC stale golden zvols

Fusebox auto-GCs clone-less goldens + orphaned instance clones every
`StaleVmReaper` tick (`Fusebox.Cleanup` → `Zfs.gc_goldens`, B-204/B-336),
keeping the 2 newest goldens per slug as warm rollback targets. If the alert is
firing, that GC is either lagging behind a burst of deploys or blocked. To force
it / inspect:

```sh
# See goldens and which are still pinned by a running instance clone:
zfs list -r -o name,refreserv rpool | grep golden

# A golden whose @ready snapshot has NO live instances/* clone is reclaimable.
# zfs destroy -r REFUSES if a clone still depends on it (fail-closed) — good.
# NEVER use -R (recursive *dependent* destroy) — it would take live clones.
sudo zfs destroy -r rpool/<...>/golden-<sha>
```

The golden re-bakes from the content-addressed artifact on the next deploy/start,
so destroying a stale one is safe (costs assemble time, not correctness).

If clones are orphaned (no live VM) and pinning goldens, the B-336 instance-clone
reaper handles them automatically; if it's wedged, check `fusebox.service` logs
for `Fusebox.Cleanup`.

## Escalation

If `available` keeps falling after GC, the host has too many live VMs/goldens for
the pool — plan capacity (evacuate a project, B-185 `zfs send/recv`, or grow the
pool). A `:critical` (< 3 GiB) is minutes from host ENOSPC; act immediately.

## See also

- `disk-high.md` — genuine disk fill (both `free` and `avail` low)
- B-204 / B-336 incidents — golden-GC + instance-clone reaping
- `host-services.md` — ZFS / fusebox host operations
