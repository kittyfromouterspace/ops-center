# Host Security Warning (unmapped)

## Symptom

A WARNING-severity host security event fired that isn't mapped to a more
specific rule. Delivered at **notify** tier (Discord), not page. This is the
catch-all default for unmapped WARNING Falco rules — `HostSecurityWarning`.

## Likely Causes

- A stock Falco rule fired on a benign host internal we haven't tuned yet
- A genuine but low-severity host security signal (sensitive-file read, etc.)
- A new Falco rule was added upstream and we haven't classified it

## Diagnostic Commands

```bash
# The Falco rule name is in the alert message ("[HOST SECURITY] <rule>: ...").
# Pull the raw events on the host to see the full context:
journalctl -u falco-modern-bpf -b --no-pager --since "-30min" | grep "<rule name>"

# Inspect the process / file from the event fields (proc.exepath, fd.name, parent).
```

## Remediation

1. **Identify the Falco rule** from the alert message and the process/file it
   flagged.
2. **If benign + recurring** — add an exception in the falco role:
   `infrastructure/roles/falco/templates/firecracker-host.yaml.j2` (append to the
   rule's `user_known_*` exception macro), then
   `ansible-playbook playbooks/site.yml --tags falco`.
3. **If it should page** — map the rule name to `HostCriticalEvent` in
   `lib/ops_center/security/event_handler.ex` `@rule_modules`.
4. **If it's a real low-severity signal** — investigate per
   `host-critical-event.md`, but no page is warranted.

## Escalation

If multiple host security signals correlate on the same host in the same window,
treat as a potential compromise and follow `host-critical-event.md`.
