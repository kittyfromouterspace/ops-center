# Runbook — `zpool_degraded`

**Rule:** `OpsCenter.Monitoring.Rules.ZpoolDegraded` (B-852)
**Tier:** notify. Warning on a redundant pool, critical on a non-redundant one.

## What this is

A zpool is not `ONLINE`.

`pools[].health` had been collected since B-434, stored, and exposed via the
`host_facts` MCP tool — and **read by nothing**. Every storage rule and both
storage convergers key on percentages. So a `DEGRADED` or `FAULTED` pool was
silent, on hosts where every byte we own lives on ZFS. This closes that.

## Read the severity — it is not decoration

| severity | means |
|---|---|
| **warning** | The pool is **redundant**. A mirror lost a leg. Replace the device, resilver, no data is at risk. Act today, not this second. |
| **critical** | The pool has **no redundancy**, or the state is unrecoverable (`FAULTED`/`UNAVAIL`/`REMOVED`/`SUSPENDED`). There is nothing to resilver from. |

A `warning` here is still the one that matters most in the long run: the *second*
failure is what costs everything, and until B-852 nothing said a word about the
first.

If the alert says redundancy "could not be determined", treat it as
non-redundant until `zpool status` says otherwise. The rule fails toward the
louder severity on purpose.

## Fleet geometry (measured 2026-07-30)

| host | pools | shape |
|---|---|---|
| server4 | `bpool`, `rpool` | both **mirrored NVMe**; rpool holds everything |
| server6 | `bpool`, `rpool` | both **mirrored NVMe** |
| server7 | `bpool`, `rpool` | both **mirrored NVMe** |
| server5 | `bpool`, `rpool` | **mirrored NVMe** (2× 512 GB) — PostgreSQL, `meili_recvbase` |
| server5 | `hot` | **single SATA SSD, no redundancy** — every VM instance, meili, coding_agent + chat-service sidecars |
| server5 | `cold` | **single 7200rpm HDD, no redundancy** — artifacts, VictoriaLogs, zfs backups |

server5 is tiered **by design**, not by accident. Its `host_vars` reason it
through explicitly — `hot` is described as "the firecracker/**regenerable**
tier", and every dataset placed there is individually justified as regenerable.
The box has 2× 512 GB NVMe, one SATA SSD and one HDD; mirroring `hot` or `cold`
would need disks it does not have. The trade is sound. What was missing was
anyone being *told* about it at 3am, which is what the alert now does.

## Triage

```
zpool status -v <pool>          # which device, and is a resilver running?
zpool status -x                 # one-line "all pools healthy" or the problems
smartctl -a /dev/<dev>          # is the disk actually dying?
```

## If the pool is REDUNDANT

Normal ZFS disk replacement. On the hosting provider, a failed disk is a support ticket:

```
zpool offline <pool> <device>
# ... physical replacement ...
zpool replace <pool> <old-device> <new-device>
zpool status <pool>             # watch the resilver to completion
```

Do not let a resilvering pool sit unattended — the alert stays lit until it is
`ONLINE`, which is the point.

## If the pool is NOT redundant — what has to be rebuilt

There is no resilver. The question is what the pool held and where each thing
comes back from. **This is the part that makes server5's design safe, and it
only works if it is actually followed.**

### server5 `hot`

| dataset | rebuild from |
|---|---|
| `hot/firecracker` (VM instances) | Artifacts + the nightly prebaked base. Every VM rootfs is a *derivation* (manifest §1.3): fusebox reassembles `<slug>_<hash>.ext4` from the distributed tarball. Stop the VMs, recreate the pool, let the reconciler converge. |
| `hot/meili` | The Meili transport. `meili_recvbase` lives on the **mirrored** `rpool`, and a serving index is re-cloned from a received snapshot (B-194 adopt path). |
| `hot/coding_agent` (32 G sidecar) | Re-clones its target repos and re-installs the asdf toolchain from source (~5-10 min). Declared regenerable in `host_vars`. |
| `hot/chat-service` (4 G sidecar) | Volatile cluster/session state and spool only — **durable messaging data is in PostgreSQL** (B-514), which is on the mirror. |

So a `hot` loss on server5 is an outage of that host's VMs, recovered by
reconciliation, not a data-loss event. Its peer keeps serving throughout
(every project runs on both compute hosts).

### server5 `cold`

| dataset | rebuild from |
|---|---|
| `cold/artifacts` | Content-addressed and re-copyable from a peer — `present_on_servers` tracks which hosts hold each hash, and distribution re-fetches. Nothing unique lives here. |
| `cold/vlogs` | **Empty — see B-857.** The dataset is mounted at `/var/lib/victoria*logs*` while VictoriaLogs actually writes to `/var/lib/victoria*-*logs`, so it has never held anything. VL's real 1.3 G sits on `rpool/var/lib` (the mirror). |
| `cold/backups` | `/var/backups/zfs` — provisioned and never used (96 K). Offsite backups live on server3 + Tarsnap (B-840). |

So as things actually stand, **losing `cold` costs only artifacts, and those
re-copy from a peer.** That is a better position than the layout implies, and it
is an accident: the dataset meant to hold the one non-reconstructible thing on
this pool is empty because of a one-character path mismatch (B-857).

Once B-857 is fixed, VL history WILL live here and will be the one thing on
either pool that does not come back — logs are not replicated. Re-read this line
after that lands.

## Why this does NOT fire just because a pool lacks redundancy

server5 would then be permanently amber, and an always-amber hygiene signal
teaches people to ignore hygiene signals — the `be_build_agent` failure (B-819)
that both B-826 and B-836 had to design around. Redundancy is a **fact carried
into the alert**, not a reason to raise one.

## Related

- `host-storage-pressure.md` — the capacity dimension (pool %, meili mount,
  snapshot bloat). Different question, same feed.
- B-852 — the ticket, including the open question of whether `cold/artifacts`
  should move off the spinning disk (it is on the deploy critical path, and
  `hot` has ~587 G free).
