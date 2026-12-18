# SSH Brute-Force Attack

## Symptom

Rapid failed SSH authentication attempts detected from a single source IP. Thresholds: ≥5 failures in 5min (warning), ≥20 in 30min (page).

## Likely Causes

- Automated SSH scanner targeting port 22
- Compromised botnet attempting credential stuffing
- A misconfigured service repeatedly retrying SSH connections

## Diagnostic Commands

```bash
# Check recent failed SSH attempts
grep "Failed password" /var/log/auth.log | tail -50

# Count failures by source IP
grep "Failed password" /var/log/auth.log | awk '{print $(NF-3)}' | sort | uniq -c | sort -rn | head -10

# Check fail2ban status
fail2ban-client status sshd

# Check if the IP is already blocked
nft list element inet filter blacklist 2>/dev/null || echo "No blacklist set"

# Verify SSH is key-only
grep -E "PasswordAuthentication|PubkeyAuthentication" /etc/ssh/sshd_config
```

## Remediation

1. **Check fail2ban.** If fail2ban is running, it should auto-block after 5 failures. Verify: `fail2ban-client status sshd`.
2. **Block the IP manually** if fail2ban is slow:
   ```bash
   nft add element inet filter blacklist { <IP> }
   ```
3. **Verify password auth is disabled** in `/etc/ssh/sshd_config`:
   ```
   PasswordAuthentication no
   ```
4. **Check for successful logins** from the same IP: `grep "Accepted" /var/log/auth.log | grep <IP>`

## Escalation

If ≥50 failures in 1 hour or if any successful login from the attacking IP:
1. Page via Discord `@ops`
2. Rotate SSH keys if any successful login from attacker
3. Follow host-critical-event.md if successful compromise suspected
