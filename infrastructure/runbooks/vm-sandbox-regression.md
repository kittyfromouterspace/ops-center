# VM sandbox regression — a VMM outside the declared posture (B-2753)

An alert of type `vm_sandbox_regression` means the per-host guard
(`fc-sandbox-guard.timer`, every 2 minutes) found a running firecracker VMM
whose confinement does not match the posture declared in `/etc/fusebox/env`:

- sandbox expected but `NoNewPrivileges` is off;
- `CapEff` exceeds the sandbox set (root mode: CAP_NET_ADMIN + CAP_DAC_OVERRIDE;
  uid mode: none at all);
- the uid drop is declared for that VM but the VMM runs as uid 0 (or vice versa);
- the VMM was started with `--no-seccomp`.

This is page-tier security: between the B-2716 sandbox and the B-2753 uid drop,
the VMM is the only layer between a guest compromise and host root — a VMM
outside the posture reduces that to whatever remains (sometimes just the cookie).

## First 10 minutes

1. Read the alert metadata: `vm`, `pid`, `uid`, `cap_eff`, `nnp`,
   `sandbox_mode`, `uid_mode`. The `message` names the exact violation.
2. On the named host, inspect the live unit:

       systemctl show fusebox-vm-<vm> -p NoNewPrivileges -p CapabilityBoundingSet -p User -p Group
       ps -o user,pid,args -p <pid>

3. Compare with the declared posture:

       grep -E 'FUSEBOX_VM_SANDBOX' /etc/fusebox/env
       git -C ~/code/ops_center grep -n 'fusebox_vm_sandbox' -- infrastructure/inventories

## Decide

**The UNIT drifted** (env says sandboxed, the running unit isn't) — a transient
unit was created without the properties: usually a fusebox release predating
the sandbox code, or a code path that bypasses `Fusebox.Systemd.Run`. Restart
the VM (fusebox recreates the unit from the current code) and watch the next
guard cycle go quiet. If it comes back, find the code path that starts VMMs
without the properties — that is a fusebox bug, ticket it.

**The POSTURE drifted** (env no longer declares what Ansible declares) —
someone edited `/etc/fusebox/env` by hand. Restore it from Ansible
(`ansible-playbook playbooks/site.yml -l <host> -t fusebox`) — never fix the
env by hand. If the drift was deliberate, change
`group_vars/firecracker_hosts.yml` (or the host_vars override) in a PR with a
reason, then re-apply.

**A VMM running with `--no-seccomp`** — treat as a possible incident: the
seccomp filter is load-bearing even inside the sandbox. Restart the VM
immediately and find what started it that way (a stray manual `systemd-run`
or firecracker invocation is the usual suspect).

## After fixing

The alert ages out on its own (2 h TTL after the last violating cycle). You do
not need to resolve it manually, but DO acknowledge with a reason while
investigating. If the same VM regresses repeatedly, that is the fusebox
restart path dropping properties — file it against the epic (B-2709), not the
guard.

## Context

- Guard: `roles/firecracker` — `fc-sandbox-guard.timer`, 2-minute cadence,
  unprivileged `fcguard` user, reads `/proc/<pid>/status` + the fusebox env.
- Posture source of truth: `group_vars/firecracker_hosts.yml`
  (`fusebox_vm_sandbox`, `fusebox_vm_sandbox_uid`).
- B-2716 shipped the sandbox (fleet-wide 2026-11-14); B-2753 adds the uid drop
  (canary rollout — `fusebox_vm_sandbox_uid` per host).
- A VMM legitimately outside the posture (operator disabled the sandbox in
  Ansible) does NOT page: the guard compares against the DECLARED posture.
  Silencing the guard timer itself, on the other hand, is silencing the
  signal — if you must, leave a note on the epic first.
