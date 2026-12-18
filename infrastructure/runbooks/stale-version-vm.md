# Runbook: stale-version VM (a VM running at a hash nobody wants)

**Alert:** `stale_version_vm` · **Rule:** `OpsCenter.Monitoring.Rules.StaleVersionVm` · **Tier:** notify · **B-1060**

**Symptom**
- `StaleVersionVm` fires: "VM `<name>` on `<server>` is running `<slug>` at `<hash12>`, which is neither the desired version nor part of a recent swap".
- The control plane says everything is fine. `deployment_status` reports the replica **converged**, and it is not lying — it is describing the *other* VM of the same placement.

The VM is holding memory, a rootfs, a tap and (usually) a PgBouncer client slot
that nothing accounts for. On 2026-08-11 two of these on server4 —
`example-app-28e541028927` for 12 h and `other-app-1b9962ee92b7` for 40 h —
took the host to 8.1 GB available of 64 GB with zram at 100%, and it OOM-killed
a example_app ingest VM.

**Why nothing else sees it**

`replica_states` is keyed `(project, server, placement)`. Two VMs of one
placement write to one row, last-writer-wins, so the surviving VM's heartbeat
overwrites the leaked one's and the row reads converged. `OrphanVmReaper` reads
that table, so it is structurally blind here. This rule reads kernel truth
(`RunningVms` → `Fusebox.KernelTruth.scan/0`) instead.

**Likely Causes**
1. **A reap that reported success it did not achieve (most common).** If fusebox's registry has lost the VM, `stop_vm` answers `:not_found`, which used to be mapped to `:ok` — the swap phase advanced and the VM stayed. Fixed in fusebox by B-1057; a fleet running an older fusebox still does this.
2. **A swap abandoned mid-flight**, leaving the outgoing VM with no attempt row to finish it.
3. **A placement removed from `Project.composition`** — manifest §1.7: dropping a placement has no removal path, so the VM leaks by design until someone stops it.
4. **A deliberate pin** an operator started by hand and did not clean up.

**Diagnostic Commands**
```bash
# Kernel truth for the host — the two VMs of one placement are visible here and
# nowhere else.
fusebox-ctl list | grep <slug>

# What the control plane believes (will say converged — see above).
#   ops-center MCP: deployment_status
#   ops-center MCP: running_vms          # per-VM kernel truth, fleet-wide

# Is the fusebox on that host tracking its VMs at all? A long list here means
# the reap is the problem, not this VM (B-1057/B-1059).
ssh -p 22 root@<host> "journalctl -u fusebox --since '1 hour ago' | grep -c kernel-only"

# What the leaked VM is actually costing.
ssh -p 22 root@<host> "systemctl show fusebox-vm-<name> -p MemoryCurrent -p ExecMainStartTimestamp"
```

**Remediation**

1. **Confirm it is genuinely unwanted.** The hash in the alert must match neither `desired_version` nor an in-flight swap. If a swap IS running, this is `SwapDrainStalled`'s business — let the drain finish.

   **And confirm it is not serving (B-1883).** Since 2026-10-10 the rule only fires when the same host also runs a *current* VM of the same placement — but check anyway: `fusebox-ctl list | grep <slug>` must show that sibling, and `show servers state be_<slug>` on the HAProxy runtime socket must point the host's slot at the sibling's IP, not the stale VM's. A host's only VM of a placement at an old hash is a rolling hold or a failed swap and is SERVING; stopping it took other_app's rollout into a gate deadlock on 2026-10-10. The operator `recycle_vm` now refuses a healthy VM mid-rollout or with no healthy peer unless `force: true`.

2. **Stop it by name.**
   ```bash
   ssh -p 22 root@<host> "fusebox-ctl stop <vm_name>"
   ```
   **Not `recycle_vm`** — that is per-server and cannot target one of two
   co-located placements; it will act on the wrong VM.

3. **If several VMs are listed at once, stop and look at fusebox first.** A host
   whose registry has lost its VMs produces this alert for all of them at once,
   and stopping them one by one treats the symptom. Check the `kernel-only`
   count above; if it is non-zero, the host needs the B-1057/B-1058/B-1059
   fusebox build, and `Fusebox.Cleanup` may also have deleted those VMs'
   instance directories (`/var/lib/firecracker/instances/<name>`), which means
   they will not survive a fusebox restart.

4. **If the cause was a removed placement**, the fix is the composition, not the
   VM: manifest §1.7 wants the desired placement set to be a database fact.
   Stopping the VM by hand is the escape hatch, not the mechanism.

**Escalation**

- The VM will not stop, or comes back: the host's fusebox is not healthy. `infrastructure/runbooks/host-services.md` §Fusebox.
- The host is already under memory pressure: `vm-capacity.md` and `host-swap-high.md` — stopping the leak is the immediate relief.
- Leaks keep appearing after the fusebox fix is deployed: that is a new failure, not this one. File it with the `fusebox-ctl list` output and the swap history for the placement (`swap_attempts` rows).
