# Unexpected Listening Socket on Host

## Symptom

A TCP socket in LISTEN state was detected on an unexpected port by PeriodicScanner's network scan. The port is not in the `host_expected_listening_ports` list.

## Likely Causes

- A new service was started that binds to a port (e.g., dev tool, debug server)
- A process crashed and its port was re-bound by a different process
- An attacker planted a backdoor listener
- A temporary tool was started by an operator (e.g., `python -m http.server`)

## Diagnostic Commands

```bash
# Identify the process listening on the port
ss -tnlp | grep :<port>

# Get full process details
ps auxf | grep <pid>

# Check if the port is being forwarded via nftables
nft list ruleset | grep <port>

# Compare to expected listeners
ss -tnlp | awk '{print $4}' | grep -oP ':\d+$' | sort -u
```

## Remediation

1. **Identify the process** using `ss -tnlp`.
2. **If legitimate**, add the port to `host_expected_listening_ports` in `infrastructure/roles/falco/defaults/main.yml` and re-run the playbook.
3. **If not expected**, kill the process: `kill <pid>`.
4. **If the process respawns**, find its parent and the managing service.

## Escalation

If the listener is on a high-numbered port with no obvious process, or the process binary is not in a standard path:
1. Treat as potential backdoor
2. Kill the process and follow host-critical-event.md
