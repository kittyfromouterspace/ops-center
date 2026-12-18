# Host Critical Security Event

## Symptom

Falco or PeriodicScanner detected a CRITICAL security event on a bare-metal host (e.g., privilege escalation, kernel module loading, eBPF abuse, critical config tampering, crypto miner detection).

## Likely Causes

- An attacker gained access to the host and is escalating privileges or loading kernel modules
- A compromised process is attempting to hide via eBPF or load a rootkit
- Misconfigured automation triggered a false positive (check recent Ansible runs)
- Legitimate kernel module update (check `apt list --upgradable`)

## Diagnostic Commands

```bash
# Check Falco alerts timeline
fusebox-ctl security-events --severity critical --last 1h

# Check what triggered the alert
fusebox-ctl security-events --rule <rule_name> --last 30m

# Review running processes for anomalies
ps auxf | grep -v -f /etc/fusebox/security/process_whitelist.json

# Check for unexpected kernel modules
lsmod | diff - <(cat /etc/fusebox/security/declared_state/kernel_modules.txt)

# Check auth log for brute-force or unauthorized access
tail -100 /var/log/auth.log

# Verify file integrity
fusebox-ctl fim-check --path /etc/passwd,/etc/shadow,/etc/ssh/sshd_config

# Check network connections for unexpected outbound
ss -tnp | grep -v -E '10\.|192\.168\.|127\.'
```

## Remediation

1. **Assess severity.** If the alert is from Falco real-time (privilege escalation, kernel module, eBPF), treat as active compromise until proven otherwise. If from PeriodicScanner, it may be a stale detection.

2. **Verify false positive.** Check if a recent Ansible run or `apt upgrade` explains the event. If yes, acknowledge the alert with reason "ansible-deploy false positive" and close.

3. **Isolate if confirmed.** If compromise is confirmed:
   - `systemctl stop falco` (prevent further eBPF tampering — Falco itself may be compromised)
   - `nft add rule inet filter input drop` (block all inbound except SSH from management IP)
   - Do NOT reboot — preserve forensic state
   - Take memory dump: `dd if=/dev/mem of=/root/forensic-mem.dump bs=1M count=512`

4. **Rotate credentials.** Rotate all secrets that the host had access to (WireGuard keys, internal API token, SSH keys). See playbook S12.

5. **Engage incident response.** Follow playbook S12 (incident response). Create incident document at `docs/security-incident-YYYY-MM-DD-<slug>.md`.

## Escalation

If remediation fails or compromise is confirmed:
1. Page the on-call operator via Discord `@ops`
2. Open an incident at https://ops-center.example.com/incidents
3. Check if other host is also compromised (Falco alerts on server2)
4. If both hosts compromised: full infrastructure rebuild from Ansible (playbook `rebuild-server.yml`)
