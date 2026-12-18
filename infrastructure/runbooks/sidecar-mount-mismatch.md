# Sidecar Mount Mismatch

**Symptom:** a sidecar zvol is attached to a VM but is not mounted where it
should be — so the workload writes to the VM's **rootfs** instead, and the
sidecar sits there unused.

Nothing is down when this fires. The app serves normally, from the wrong
filesystem, until the rootfs fills.

## Why this rule exists (B-1542, 2026-09-12)

Every example_app VM had its scratch zvol mounted at:

```
/dev/vdb on /'/mnt/scratch' type ext4
```

**with literal single-quote characters in the path.** There was a top-level
directory in each guest named `'`. Meanwhile `/mnt/scratch` was a plain directory
on the rootfs, which is where every byte — and every DuckDB spill — actually
went:

```
example-app-compute  /dev/root 16G  15G  808M  95%    <- 808 MB from full
example-app-parse    /dev/root 16G  12G  3.0G  81%
```

…while 64 GB volumes sat empty beside them. Spills died against a 40 GB budget
the rootfs could never honour, and the resulting ticket reasonably but wrongly
concluded the volumes were too small.

**Every signal was green.** Heartbeat healthy, VM running, reconciler converged,
`host_facts` reporting the zvol present with clean ext4. `VmDiskPressure`
eventually fires, but on the rootfs — which reads as "give this VM a bigger
disk", not "its sidecar went to a bogus path".

## The diagnostic trap: `df` lies by being helpful

```bash
df -h /mnt/scratch          # ← answers about the WRONG filesystem
```

`df` silently falls back to the **containing** filesystem when a path is not its
own mount point. It reported `/dev/root 16G` with total confidence. Use:

```bash
mount | grep vdb                       # where the volume ACTUALLY is
cat /proc/partitions                   # is vdb even attached?
ls -la / | grep "'"                    # the tell-tale quoted directory
```

## How the rule sees it from outside the VM

ext4 records the last mount path **in the superblock**, so `dumpe2fs -h` answers
"where did this land" from the host, about a filesystem mounted inside a guest,
without entering the VM and whether or not the VM is running:

```bash
dumpe2fs -h /dev/zvol/rpool/scratch/example_app_parse | grep -E 'Last mounted on|Free blocks|Block count'
```

`Fusebox.HostFacts` already performed this read for B-872's ext4 error count;
B-1544 carries `last_mounted_on` and the block counts along with it.

**The rule does not need to know the intended mount point.** Resolving each
placement's `SIDECAR_MOUNT` through the env surface would couple the detector to
the very machinery whose breakage it exists to catch (the B-1456 codec). A
malformed path is self-evidently wrong with nothing to compare against.

## Findings

| finding | severity | means |
|---|---|---|
| `malformed_mount_path` | **critical** | The recorded path contains a quote, whitespace, a backslash, or is relative. No correct configuration produces any of these. |
| `never_mounted` | warning | Declared by a project, and ext4 reports no last-mount record. Legitimate briefly between provisioning and first boot. |

`corroborated_by_usage: true` means the volume is also essentially empty (<2% of
blocks used) — mounted-wrong *and* unused is conclusive. `false` means something
wrote to the bogus path, which is still wrong and still worth fixing.

A volume **not declared** by any project is ignored entirely. A hand-made zvol is
an operator's own business.

## Remediation: recreate the VM, do not remount by hand

**The guest init script is baked into the image at assembly time.** Fixing it in
fusebox and deploying fusebox does **not** reach a running VM — only a recreate
re-runs assembly with the corrected init.

That is precisely how B-1542 persisted: the fix (fusebox `c586a2c`, artifact
`1feb7ad71b78`) deployed at 19:02 on 2026-09-11, and the affected VMs had started
at 16:16 the same day — under three hours earlier. They carried the bug for a
full day with the fix sitting on the host.

```bash
# 1. Confirm the fix is present in the DEPLOYED fusebox, not just in git
ssh -p 22 root@<host> "fusebox-ctl eval 'Fusebox.HostFacts.collect() |> Map.get(:volumes) |> inspect() |> IO.puts()'"

# 2. Recreate. A normal version swap does this as a side effect; otherwise:
#    recycle_vm over MCP, or stop and let the reconciler bring it back.

# 3. Verify from INSIDE the guest — mount, never df
ssh -p 22 root@<host> "ssh -i /var/lib/firecracker/ssh/exec_key root@<vm-ip> 'mount | grep vdb; df -h /mnt/scratch'"
# want: /dev/vdb on /mnt/scratch    and    Filesystem /dev/vdb (NOT /dev/root)
```

**Do not** fix it by mounting by hand inside the running guest. The data already
written to the rootfs path would be hidden underneath the new mount, and the next
restart re-runs the same broken init anyway.

**Compare VM start time against the fix's deploy time** before concluding a
guest-side bug is fixed:

```bash
ssh -p 22 root@<host> "fusebox-ctl list"          # VM name carries the artifact
# and check when the fusebox artifact carrying the fix was deployed
```

## Sizing, if you get here from a "volume too small" alert

Read [B-1542]. The standard, once mounts are correct:

* **merge-capable nodes: 64 GB** — 40 GB `DUCKDB_MAX_TEMP_SIZE` plus working room
  for gold_build staging and bulk zips sharing the volume;
* **ingest: 128 GB** — genuinely used (72 GB in use at the time of writing);
* **other scratch: 32 GB**.

Every zvol carries `refreservation == volsize`, so allocated-but-unused space
leaves the pool whether written or not — the B-204 shape where `/` reports ENOSPC
while `zpool list` still shows FREE. Spare headroom lives on **server5's `hot`
pool** (952 GB, ~1% used), not on server6.

## Related

* [`sidecar-volume-corrupt.md`](sidecar-volume-corrupt.md) — the ext4 *error*
  half of the same superblock read (B-872).
* [`vm-capacity.md`](vm-capacity.md) — `VmDiskPressure`, which fires on the rootfs
  and is the symptom this rule explains.
