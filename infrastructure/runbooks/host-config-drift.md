# Configuration Drift from Declared State

## Symptom

An on-disk configuration file no longer matches its Ansible-declared reference copy in `/etc/fusebox/security/declared_state/`. Detected by PeriodicScanner's config drift scan.

## Likely Causes

- Ansible was run with `--check` mode (no actual changes applied)
- An operator manually edited a config file
- A process overwrote the config at runtime
- Deploy script modified a service file

## Diagnostic Commands

```bash
# Show drift details
diff /etc/nftables.conf /etc/fusebox/security/declared_state/nftables.conf
diff /etc/ssh/sshd_config /etc/fusebox/security/declared_state/sshd_config
diff /etc/wireguard/wg0.conf /etc/fusebox/security/declared_state/wg0.conf

# Check file permissions and ownership
ls -la /etc/nftables.conf /etc/ssh/sshd_config /etc/wireguard/wg0.conf
```

## Remediation

1. **Reconcile via Ansible.** `ansible-playbook site.yml --tags <role>` to re-apply the declared state.
2. **If the drift is intentional**, update the Ansible template to reflect the desired state.
3. **Verify after reconciliation** by running the drift check again.

## Escalation

If drift reappears after reconciliation:
1. Identify what is modifying the file (check process list, cron jobs, timers)
2. If the modifying process is unknown, treat as potential compromise
