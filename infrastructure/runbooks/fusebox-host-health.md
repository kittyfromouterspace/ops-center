# Fusebox Host Health

**Symptom:** Fusebox host resource burn rate > 3× over the 2-hour window (disk, memory, or VM count trending toward critical).

## Likely Causes

- Host disk filling (build artifacts, logs, orphaned VM images)
- Too many VMs running on one host (memory pressure)
- Build artifact GC backlog
- VictoriaLogs retention consuming disk
- Pre-baked image build accumulation

## Diagnostic Commands

```bash
# Check host disk on both servers
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h 'df -h / /var/lib/firecracker /var/log'
done

# List all VM images and their sizes
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    'du -sh /var/lib/firecracker/artifacts/*/ 2>/dev/null | sort -rh | head -10'
done

# Check VM count
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h 'fusebox-ctl list | wc -l'
done

# Check memory
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h 'free -h'
done
```

## Remediation

1. **If disk is filling:** Run `mix opscenter.artifacts.gc` or the `ArtifactGc` Oban job.
2. **If many VMs are running:** Check for orphaned VMs with `fusebox-ctl list --all` and reconcile via `/drift`.
3. **If build cache is large:** Clean `/var/lib/build_agent/cache/` on server1.
4. **If VictoriaLogs retention is too high:** Adjust retention in the VictoriaLogs config.

## Escalation

If resources reach critical levels (disk > 95%): the `DiskHigh` rule will page. See `infrastructure/runbooks/disk-high.md`.
