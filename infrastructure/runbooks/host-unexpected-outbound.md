# Unexpected Outbound Connection from Host

## Symptom

An outbound network connection from the host to a non-internal IP was detected by Falco or PeriodicScanner's network scan.

## Likely Causes

- A new dependency or service was added that makes outbound calls (e.g., API integration, webhook)
- DNS resolution or package update traffic
- A compromised process is exfiltrating data or phoning home
- WireGuard or HAProxy health checks to external endpoints

## Diagnostic Commands

```bash
# Identify the connection and process
ss -tnp | grep <destination_ip>

# Check recent outbound connections
ss -tnp state established | grep -v -E '10\.|192\.168\.|127\.'

# Check DNS queries for the destination
journalctl -u systemd-resolved --since "5 min ago" | grep <ip>

# Check if the connection persists
watch -n 2 "ss -tnp | grep <destination_ip>"
```

## Remediation

1. **Identify the process** making the connection using `ss -tnp`.
2. **Verify the destination.** If it's a known service (GitHub API, Let's Encrypt, DNS), it's legitimate.
3. **If legitimate**, document it and consider adding to the expected outbound list.
4. **If suspicious**, kill the process and investigate the binary.

## Escalation

If the connection is to a known malicious IP or exfiltration pattern:
1. Block immediately: `nft add element inet filter blacklist { <IP> }`
2. Follow host-critical-event.md
