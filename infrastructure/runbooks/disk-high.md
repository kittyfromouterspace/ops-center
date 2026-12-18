# Disk High

**Symptom:** Disk usage on a bare-metal host is >95%. Builds, logs, and artifact storage are about to fail.

## Likely Causes

1. **Artifact bloat.** Old `.ext4` images accumulated faster than `ArtifactGc` reaps them.
2. **Log accumulation.** Application logs or VictoriaLogs data grew unbounded.
3. **Build temp files.** The build agent left intermediate files in `/tmp` or the build workspace.
4. **VM disk images.** Firecracker VM rootfs images are large and not being cleaned up on stop.
5. **Database WAL growth.** Patroni replication lag caused WAL to accumulate.
6. **ZFS golden-zvol reservation exhaustion (B-204).** On the ZFS hosts each deploy SHA bakes a golden zvol with a full `refreservation`; orphaned goldens accumulate and exhaust the pool's *allocatable* space — the host root hits ENOSPC while `zpool free` is still non-trivial.
7. **Derived boot-image + release landing-zone accumulation (B-455).** `/var/lib/firecracker/images/<slug>_<hash>.ext4` (one per historical deploy — local derivations, deliberately not artifact-tracked per manifest §1.3/B-120) and `/var/lib/firecracker/releases/<slug>/<slug>_<timestamp>.tar.gz` (the build agent's upload landing area; duplicates of content-addressed artifacts). **GC'd automatically since 2026-08-10** — if this is your cause, the sweep has regressed; see Cause 7. Twice reached ~250-300G per host before then (2026-07-03: ~150G + ~87G on server4; 2026-08-10: 188G + 78G on server4, 296G on server5).

## Diagnostic Commands

```bash
# 1. Disk usage breakdown
ssh -i ~/.ssh/id_ed25519 -p 22 root@<host_ip> \
  "df -h && du -sh /var/lib/firecracker/artifacts/* /var/log /tmp 2>/dev/null"

# 2. Largest files on disk
ssh -i ~/.ssh/id_ed25519 -p 22 root@<host_ip> \
  "find /var/lib/firecracker/artifacts -type f -exec ls -lh {} + | sort -k5 -hr | head -20"

# 3. Artifact GC status
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "PGPASSWORD='...' psql -h 127.0.0.1 -p 6432 -U ops_center -d ops_center -c \
    \"SELECT project_id, artifact_hash, status, present_on_servers \
      FROM build_artifacts WHERE status='gc_eligible' LIMIT 10;\""

# 4. VictoriaLogs disk usage
ssh -i ~/.ssh/id_ed25519 -p 22 root@<host_ip> \
  "du -sh /var/lib/victoria-logs 2>/dev/null || echo 'no victoria-logs dir'"

# 5. Running VMs and their disk footprint
ssh -i ~/.ssh/id_ed25519 -p 22 root@<host_ip> \
  "fusebox-ctl list && ls -lh /var/lib/firecracker/vms/ 2>/dev/null"
```

## Remediation

### Cause 1 — Artifact bloat

Force artifact GC:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "curl -X POST http://localhost:4000/admin/jobs/trigger -d '{\"job\":\"artifact_gc\"}'"
```

Or manually delete old artifacts (be careful not to delete hashes referenced by current `ProjectIntent`):

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@<host_ip> \
  "find /var/lib/firecracker/artifacts -type f -mtime +7 -delete"
```

### Cause 2 — Log accumulation

Truncate old logs:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@<host_ip> \
  "journalctl --vacuum-time=3d && find /var/log -type f -name '*.log' -mtime +7 -delete"
```

### Cause 3 — Build temp files

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@<host_ip> \
  "find /tmp -type f -mtime +1 -delete && docker system prune -f 2>/dev/null || true"
```

### Cause 4 — VM disk images

Check if stopped VMs left orphaned images:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@<host_ip> \
  "fusebox-ctl cleanup-orphaned-images"
```

### Cause 5 — Database WAL growth

If replication is restored, WAL will be consumed automatically. If not, see `patroni-leader-absent.md`.

### Cause 6 — ZFS golden-zvol reservation exhaustion (B-204)

**The tell:** the pool root dataset's `available` is near 0 while `zpool list` still shows non-trivial `FREE`. A plain free-space alert misses this — check `available` (reservation-aware), not `free`:

```bash
ssh -p 22 root@<host_ip> "zfs list -o name,used,available,refreservation rpool && zpool list rpool"
```

Fusebox GCs clone-less goldens automatically every 5 min (`StaleVmReaper` → `Fusebox.Zfs.gc_goldens/0`), keeping the in-use set + the 2 most-recent per slug, and emits `[:fusebox, :zfs, :pool_pressure]` telemetry (warns under 10 GiB `available`). To force a pass or check what it sees:

```bash
# What's in use (origin of each live instance clone) vs all goldens:
ssh -p 22 root@<host_ip> "fc=rpool/firecracker; \
  echo IN_USE:; zfs list -H -r -t volume -o origin \$fc/instances | grep @ready | sed s/@ready// | sort -u; \
  echo GOLDENS:; zfs list -H -r -t volume \$fc/golden"
```

**Manual safe destroy** (only if the auto-GC is wedged): a golden is orphaned when its `@ready` snapshot is the origin of *no* instance clone. Destroy with `zfs destroy -r` — **NEVER `-R`** (`-r` refuses if a clone depends, so it is self-protecting; `-R` would delete the dependent clone = a running VM's rootfs):

```bash
ssh -p 22 root@<host_ip> "zfs destroy -r rpool/firecracker/golden/<slug>_<sha>"
```

Re-baking a destroyed golden from its content-addressed artifact is cheap, so keep only a couple per slug. **Note:** stale *instance* clones of non-running VMs pin their goldens (conservatively kept) — reaping those is owed follow-up; until then a golden stays until its stale clone is removed.

### Cause 7 — Derived boot images + release landing zone (B-455)

**Automatic since 2026-08-10 (fusebox `41d14049e4e0`). The manual recipe below is
superseded — reach for it only to confirm a diagnosis, not as the fix.**
`Fusebox.Cleanup` sweeps both every 5 minutes:

* **images** — `<slug>_<sha256>.ext4` outside the keep-5 newest for its slug,
  older than 24 h, and not backing a running VM (short hash from kernel truth).
* **releases** — `<slug>_<timestamp>.tar.gz` outside the keep-2 newest for its
  project and older than 7 days.

Both are rebuildable, so the guards protect what is *in flight or in use*, not
data. Confirm a tick is doing its job with:

```bash
ssh -p 22 root@<host_ip> 'journalctl -u fusebox --since "10 min ago" \
  | grep -cE "Removing old derived image|Removing stale release tarball"'
```

**Do not trust that count as the number of files removed** — a large first sweep
logs thousands of lines in one tick and journald's rate limiter drops a chunk of
them (the 2026-08-10 sweep logged 714 of 883 tarball removals). Count the files
on disk instead.

If the counts stay at 0 while `images/`/`releases/` keep growing, the sweep has
regressed — read `cleanup_old_images/3` in fusebox. Its predecessor ran for two
months removing nothing, because the grouping regex predated B-120's
content-addressed naming and silently put every file in its own group.

<details>
<summary>Superseded manual recipe (pre-2026-08-10)</summary>

```bash
# Stale derived images: keep hashes that are any project's desired/observed
# version (12-char prefixes from `deployment_status`), keep anything <1 day old
# (mid-swap derivations), delete the rest:
ssh -p 22 root@<host_ip> 'KEEP="<hash1> <hash2> ..."; cd /var/lib/firecracker/images; \
  for f in *_*.ext4; do h=${f##*_}; h=${h%.ext4}; keep=no; \
    for k in $KEEP; do case $h in $k*) keep=yes;; esac; done; \
    [ $keep = no ] && [ -z "$(find "$f" -mtime -1)" ] && rm -f "$f"; done'

# Landing-zone tarballs older than 7 days (only the newest is ever in flight):
ssh -p 22 root@<host_ip> 'find /var/lib/firecracker/releases -name "*.tar.gz" -mtime +7 -delete'
```

</details>

Also check the meili recvbase snapshot chain on the serving hosts — the build
box GC (B-453) does NOT prune the receive side. Keep the newest two (`send -i`
base + rollback); the live clone's origin is destroy-protected by ZFS anyway:

```bash
ssh -p 22 root@<host_ip> 'zfs list -t snapshot <pool>/meili_recvbase'
ssh -p 22 root@<host_ip> 'zfs destroy <pool>/meili_recvbase@<old-snap>'   # never -r/-R needed for snapshots
```

## Escalation

If disk cannot be freed quickly and the host is at >98%, drain it from all projects to prevent failed deploys:

```sql
UPDATE project_intents
SET replica_servers = array_remove(replica_servers, '<server>')
WHERE '<server>' = ANY(replica_servers);
```

This prevents new VM starts (which need disk) from failing. Free space, then add the server back.
