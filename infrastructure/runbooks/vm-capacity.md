# VM Capacity Runbook

**Symptom**
- `VmDiskPressure` fires: "VM <project>/<server> disk at N% (X/Y MB)".
- `VmMemoryPressure` fires: "VM <project>/<server> stalling on memory reclaim — PSI mem N%".

> **B-150:** `VmMemoryPressure` is a **memory-pressure** signal, not a utilization
> one. It keys off cgroup v2 `memory.pressure` PSI (`some avg10`) — the % of the
> last 10s the VM stalled waiting on memory reclaim — *not* `mem_used/mem_total`.
> A VM sitting on reclaimable page cache reads "full" but reads ~0% PSI and is
> fine; this rule only fires when the VM is actually thrashing. Guest mem % and
> the cumulative OOM-kill count ride along in the message as context. A real
> OOM-kill surfaces as a `:critical` finding that names the kill count.

**Likely Causes**
1. **Disk:** The rootfs (512 MB default) has filled up with log files, BEAM crash dumps, or accumulated release artifacts. Recent builds may have baked larger releases into the same fixed-size image.
2. **Memory:** The VM is genuinely short of RAM — too many concurrent processes, a memory leak, or a workload spike (e.g. large ETS tables) forcing the cgroup into sustained reclaim. A high guest mem % with PSI ~0 is **not** this — it's reclaimable cache, and the rule will not fire.

**Diagnostic Commands**
```bash
# Check disk usage inside the VM
fusebox-ctl ssh <vm-name> "df -h /"

# Check the actual memory-pressure stall (the signal the rule fires on)
fusebox-ctl ssh <vm-name> "cat /sys/fs/cgroup/memory.pressure"   # 'some avg10' is the alert key
# ...and OOM-kill history for this cgroup
fusebox-ctl ssh <vm-name> "grep oom_kill /sys/fs/cgroup/memory.events"

# Guest-side view (context only — high here with PSI ~0 means cache, not pressure)
fusebox-ctl ssh <vm-name> "free -m"

# Check what's using disk space
fusebox-ctl ssh <vm-name> "du -sh /opt/app /var/log /tmp 2>/dev/null"

# Check BEAM process count
fusebox-ctl ssh <vm-name> "/opt/app/bin/<release> remote -e 'IO.inspect(:erlang.system_info(:process_count))'"
```

**Remediation**

**Remediation — Disk**
1. **Immediate (unblock):** SSH into the VM and remove old release tarballs:
   ```bash
   fusebox-ctl ssh <vm-name> "rm -rf /opt/app/releases/0.1.0.*.tar.gz"
   ```
2. **Permanent:** Increase the image size:
   - Option A: Set `disk_size_mb` on the project page (OpsCenter UI) and trigger a build.
   - Option B: Rebuild the prebaked image with `fusebox-ctl image-prebake` using a larger base.
3. The reconciler will swap to the new larger image on the next converge tick.

**Remediation — Memory**
1. **Immediate:** Restart the BEAM to clear process leaks:
   ```bash
   fusebox-ctl ssh <vm-name> "/opt/app/bin/<release> restart"
   ```
2. **Permanent:** Increase `memory_mb` on the project page. This takes effect on the next `apply_config` cycle (no rebuild needed).

**Escalation**
- If disk pressure persists after increasing `disk_size_mb`, check if the build agent is producing unexpectedly large tarballs (look at build logs).
- If PSI memory stall persists after increasing `memory_mb`, check for a memory leak in the app (use `:observer` or `:recon`). A repeating `oom_kill` count is the unambiguous "increase memory_mb now" signal.
- Related backlog: B-052 (resource telemetry), B-055 (resize recommendations), B-117 (cgroup PSI telemetry), B-149 (guest MemAvailable), B-150 (this PSI rebase).
