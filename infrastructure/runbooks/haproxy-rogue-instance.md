# HAProxy rogue instance (dual master)

**Symptom:** Alert `N HAProxy master processes on <server> — one is a rogue (expected 1)`.
Two HAProxy master processes are running simultaneously on the host. Because both
bind `:80`/`:443` via `SO_REUSEPORT`, the kernel load-balances connections across
them. The rogue holds a frozen config; roughly half of external requests will hit
it and return 503 while the other half land on the healthy systemd worker.

This is the 2026-06-02/2026-06-03 class: a manual `haproxy -sf … -f /etc/haproxy/haproxy.cfg`
command run during a recovery incident spawned a second master outside systemd's
control. It outlived the incident by ~2h and caused sustained intermittent 503s.

## Immediate steps

```bash
# 1. Identify all haproxy processes and their management
ssh -p 22 root@<server_ip>
pgrep -a haproxy          # list all haproxy processes with args
systemctl show haproxy --property=MainPID  # systemd master PID

# 2. Kill the rogue master (whichever PID is NOT the systemd MainPID)
kill <rogue_master_pid>
# or, if the rogue spawned its own workers:
pkill -f 'haproxy.*master'   # kills all haproxy masters
systemctl reload haproxy     # lets systemd respawn its controlled master
```

**Verify:** after killing the rogue, `pgrep -cf 'haproxy.*master'` should return `1`.

## Safe HAProxy reload (how to avoid this in future)

Per [playbook N8](../playbook/04-network.md): HAProxy config changes must go through
the systemd master socket, never a bare `haproxy -sf …`.

```bash
# Safe and preferred: reassemble haproxy.cfg through Fusebox, then reload (B-5194)
/usr/local/sbin/haproxy-reassemble

# Reload through systemd only when the assembled file is known to be current:
# it reloads /etc/haproxy/haproxy.cfg as it is on disk
systemctl reload haproxy

# FORBIDDEN: starts a rogue master
haproxy -sf $(cat /run/haproxy.pid) -f /etc/haproxy/haproxy.cfg
```

## Why the alert uses pgrep

The check uses `pgrep -cf 'haproxy.*master'` on the Fusebox BEAM node.
HAProxy's master-worker model always runs exactly one master process per
installation. Count > 1 is unambiguous evidence of a rogue.
