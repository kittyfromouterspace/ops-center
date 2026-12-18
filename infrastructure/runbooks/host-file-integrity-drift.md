# File Integrity Drift on Host

## Symptom

A critical file on the host has changed from its FIM baseline: content hash differs, file was added, or file was removed. Detected by PeriodicScanner's file integrity scan.

## Likely Causes

- Ansible playbook run modified a managed file (expected)
- `apt upgrade` updated a system package
- Operator manually edited a configuration file
- An attacker modified a critical system file

## Diagnostic Commands

```bash
# Check what changed
fusebox-ctl fim-check --verbose

# Compare to declared state
diff /etc/nftables.conf /etc/fusebox/security/declared_state/nftables.conf

# Check who modified the file
stat /etc/nftables.conf  # check mtime

# Check recent Ansible runs
ls -lt /var/log/ansible/

# View FIM baseline for a specific file
fusebox-ctl fim-baseline /etc/passwd
```

## Remediation

1. **Verify the change.** Check if a recent Ansible run or `apt upgrade` explains the modification.
2. **If Ansible-driven**, the FIM baseline will update on the next scan tick. No action needed.
3. **If manual edit**, decide if the change should be kept (update Ansible) or reverted.
4. **If unexplained**, revert to the declared state and investigate the source of the change.

## Escalation

If multiple critical files changed simultaneously or changes include `/etc/passwd`, `/etc/shadow`, `/etc/ssh/sshd_config`:
1. Treat as potential compromise
2. Follow host-critical-event.md
