# Unexpected Process on Host

## Symptom

The `unexpected_process_on_host` alert (notify tier) fired. This `alert_type`
has **two sources with different meanings** — check the event `source` field:

- **`source: falco`** (real-time) — since 2026-06-29 this is an **attack-shape**
  detector, NOT an allowlist miss. It fires only when a process exec'd from a
  world-writable/tmp dir (`/tmp`, `/var/tmp`, `/dev/shm`, …), from memory
  (`memfd:`), from a deleted on-disk binary, or a web-facing daemon
  (haproxy/meilisearch/firecracker/jailer) spawned a shell. **Any Falco hit here
  is genuinely worth investigating** — these shapes mean dropped-miner /
  webshell / reverse-shell, not "a binary we forgot to allowlist". Rule:
  `infrastructure/roles/falco/templates/firecracker-host.yaml.j2`.
- **`source: process_scan`** (PeriodicScanner, 60s tick) — still the binary
  allowlist model: a running process whose exe isn't in
  `/etc/fusebox/security/process_whitelist.json` (rendered from
  `host_allowed_binaries`). A new legit binary here just needs allowlisting.

## Likely Causes

- **(falco)** a payload dropped to /tmp or /dev/shm and executed; a fileless
  (memfd) exec; a reverse shell spawned by a compromised web-facing daemon
- **(process_scan)** a new legitimate binary deployed but not yet allowlisted
- A temporary diagnostic command run by the operator
- An Ansible playbook triggered a one-off command

## Diagnostic Commands

```bash
# Identify the process
ps auxf | grep <process_name>

# Check who started it and when
ps -o pid,user,lstart,args -p <pid>

# Check parent process tree
pstree -p <pid>

# View the current whitelist
cat /etc/fusebox/security/process_whitelist.json | jq .
```

## Remediation

1. **Identify the process** and the exec path / parent from the event.
2. **If `source: falco`** — treat as a real lead. The exec path tells you which
   shape fired (a `/tmp` or `memfd:` exepath, or a daemon→shell parent). Confirm
   against operator/Ansible activity for that exact second; if none, escalate
   (this is the compromise path, not allowlist toil). The fix is almost never
   "add to the allowlist" — Falco no longer uses it.
3. **If `source: process_scan`** and the binary is legitimate — add it to
   `host_allowed_binaries` in `infrastructure/roles/falco/defaults/main.yml` and
   re-run `ansible-playbook playbooks/site.yml --tags falco`.
4. **Kill if suspicious.** `kill <pid>` and monitor if it respawns.
5. **If it respawns**, find the parent process and the service that manages it.

## Escalation

If the process cannot be identified or appears malicious:
1. Check FIM alerts for the same host (correlated file changes)
2. Review SSH auth log for the time window
3. Follow host-critical-event.md if multiple indicators present
