# Falco Silent — No Events Received

## Symptom

No Falco events have been received by the OpsCenter security pipeline for ≥5 minutes. Falco normally sends a steady stream of events; silence indicates Falco is down or misconfigured.

## Likely Causes

- Falco service crashed or was stopped
- Falco's HTTP output is misconfigured (wrong URL, wrong port)
- Fusebox's `/falco/events` route is not responding
- Network issue between Falco and Fusebox on localhost
- Falco's eBPF driver failed to load (kernel incompatibility)

## Diagnostic Commands

```bash
# Check Falco service status
systemctl status falco

# Check Falco logs for errors
journalctl -u falco --since "10 min ago" --no-pager

# Check Falco HTTP output config
grep -A5 "http_output" /etc/falco/falco.yaml

# Verify the endpoint is reachable
curl -X POST http://127.0.0.1:9090/falco/events -d '{"rule":"test","priority":"Info","output":"test"}'

# Check if Falco is using the modern BPF driver
falco --version
ls /sys/kernel/debug/tracing/trace_pipe

# Check Fusebox logs for HTTP errors
fusebox-ctl logs | grep falco
```

## Remediation

1. **Restart Falco.** `systemctl restart falco` and wait 30 seconds.
2. **Verify Falco is running.** `systemctl status falco` should show active (running).
3. **Check HTTP output config.** Ensure `url: http://127.0.0.1:9090/falco/events` in `/etc/falco/falco.yaml`.
4. **Test the endpoint.** `curl -X POST http://127.0.0.1:9090/falco/events` should return `{"status":"ok"}`.
5. **If eBPF driver issue**, check kernel version compatibility: `uname -r` vs Falco version.

## Escalation

If Falco cannot be restarted or eBPF driver fails:
1. PeriodicScanner provides defense-in-depth coverage while Falco is down
2. Check if kernel was updated without rebuilding Falco module
3. Re-run the Ansible falco role: `ansible-playbook site.yml --tags falco`
