# Runbook: sidecar volume corrupt (ext4 errors on a scratch zvol)

**Alert:** `sidecar_volume_corrupt` · **Rule:** `OpsCenter.Monitoring.Rules.SidecarVolumeCorrupt` · **Tier:** notify · **B-872**

A sidecar zvol's ext4 superblock has recorded errors. The filesystem is
mis-allocating blocks. This is a data-integrity alert, not a capacity one.

## Why this is quiet without the alert

Corruption on a scratch volume does not crash the app. What it does is make
`rsync` abort part-way through a directory — which is indistinguishable from a
successful partial sync. The pipeline reports progress, nothing errors, and the
downstream view of whatever fed that volume silently stops advancing.

That is exactly how it played out on 2026-08-01: the example_app ingest scratch
reached 621 ext4 errors with nothing alerting, and the only symptom anyone saw
was a project-node worker whose status had been frozen for four weeks (B-870).

## Confirm

The alert metadata names the `device` and `server`. From the host:

```sh
dumpe2fs -h /dev/zvol/rpool/scratch/<volume> | grep -iE 'filesystem state|error count'
```

- `Filesystem state: clean` and no error-count line → healthy.
- `Filesystem state: clean with errors` → **corrupt.** Note the wording: it
  unmounted cleanly and still carries recorded errors. "clean" alone is not health.
- `FS Error count: <n>` → n errors recorded. The field is absent when zero.

If the owning VM is running, its own view corroborates:

```sh
fusebox-ctl list                       # find the VM + IP
ssh -i /var/lib/firecracker/ssh/exec_key root@<vm-ip> \
  'cat /sys/fs/ext4/vdb/errors_count; dmesg | grep -i EXT4-fs | tail'
```

Signatures worth recognising:

| dmesg line | Meaning |
|---|---|
| `deleted inode referenced` | Dirent points at a freed inode — `ls` lists it, `stat` fails |
| `bad block bitmap checksum` | Allocator metadata damaged |
| `Logical block already allocated` | **Actively handing out in-use blocks — losing data now** |
| `This should not happen!! Data will be lost` | ext4 saying it plainly |

## Repair

The scratch is a **cache**. Everything on it is re-derivable — re-pulled, re-built,
re-downloaded. Do not agonise over discarding damaged entries; a clean filesystem
matters more than any file on it.

```sh
# 1. Stop ONLY this placement's VM. Do NOT use recycle_vm when two placements
#    are co-located on the host (example_app runs web + ingest on server4) — it is
#    per-server and will take the wrong one down.
fusebox-ctl list | grep <slug>
fusebox-ctl stop <vm-name>

# 2. Confirm nothing holds the device.
ps aux | grep "[z]d<N>"        # resolve N via: ls -la /dev/zvol/<pool>/<ds>/<vol>

# 3. Repair, unmounted, from the HOST. Never fsck a mounted filesystem.
e2fsck -fy /dev/zvol/rpool/scratch/<volume>
#    exit 1 = "errors corrected" — that is success, not failure.

# 4. Verify a clean second pass.
e2fsck -fn /dev/zvol/rpool/scratch/<volume>
#    exit 0 and no "FILE SYSTEM WAS MODIFIED".

# 5. Let the reconciler bring it back.
#    ops-center MCP: reevaluate
```

Then confirm `errors_count` is 0 in the new VM and the alert clears on the next
host-facts tick (~60 s).

## If it comes back after a deploy

That is **B-872** and repairing alone will not hold — the swap is co-mounting the
volume across the old and new VM.

The swap phases are `:swap_start_new` → health check → HAProxy converge → drain →
`:swap_reap_old`. The new VM attaches the sidecar at phase 1; the old one does not
release it until phase 5. ext4 is not a shared-disk filesystem, so any writes
during that window corrupt it.

`FuseboxActuator.swap_deploy_opts/4` must resolve `stop_existing` through
`Placements.resources/3` (placement override → project fallback), **not**
`project.sidecar_path`. A project that declares its sidecars per composition
entry has a NULL project-level field, so reading it skips the serialization while
`sidecar_drive_for(res)` still attaches the drive.

Until that fix is deployed, protect the volumes by pausing the project so no swap
can run:

```
ops-center MCP: pause_project(<slug>)     # running VMs keep serving
ops-center MCP: resume_project(<slug>)    # once the fix is live
```

## Check the neighbours

Corruption needs writes in flight during the co-mount window, so sibling volumes
on the same project are often clean purely because they were idle. Survey them
all rather than assuming:

```sh
for p in /dev/zvol/*/*/*; do
  printf '%s ' "$p"
  dumpe2fs -h "$p" 2>/dev/null | grep -iE 'filesystem state|fs error count' | tr '\n' ' '
  echo
done
```

## Related

- **B-872** — the co-mount root cause and its fix
- `infrastructure/runbooks/troubleshooting.md` — general VM recovery
