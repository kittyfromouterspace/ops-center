# Server Rebuild Runbook

Complete guide for rebuilding a server from scratch after a wipe, OS reinstall, or catastrophic failure.

## Prerequisites

- Fresh Debian 13 (recommended) or Ubuntu 26.04 install on the target server — see `docs/host-os.md` and `scripts/bootstrap/root-on-zfs-bootstrap.sh`
- SSH access (port 22 initially, will be moved to 22)
- The other server must be running with a healthy PostgreSQL/Patroni cluster
- Ansible vault password

## Quick Recovery (automated)

The `rebuild-server.yml` playbook automates the full recovery:

```bash
cd infrastructure

# Rebuild server1 (server2 is the current leader):
ansible-playbook -i inventories/production/hosts.yml playbooks/rebuild-server.yml \
  --limit server1 \
  -e leader=server2

# Rebuild server2 (server1 is the current leader):
ansible-playbook -i inventories/production/hosts.yml playbooks/rebuild-server.yml \
  --limit server2 \
  -e leader=server1
```

This runs 7 phases:
1. Base infrastructure (common, SSH hardening, fail2ban, WireGuard)
2. Core services (HAProxy, PostgreSQL/Patroni, PgBouncer, VictoriaLogs)
3. Monitoring — RETIRED (B-170): the VictoriaMetrics stack (node_exporter +
   vmagent + VictoriaMetrics) is gone; host metrics ride the fusebox heartbeat.
   VictoriaLogs stays (Phase 2).
4. VM infrastructure (Firecracker, Podman, Fusebox, db_backup, firewall)
5. Cluster networks (management VXLAN + per-project VXLANs)
6. PostgreSQL replica recovery (pg_basebackup from leader)
7. Build infrastructure (build VM, base images — server1 only)

## After Rebuild

### Deploy Fusebox binary

The Fusebox role sets up config/user/systemd but doesn't deploy the binary. Deploy via OpsCenter:

```bash
# Trigger a Fusebox deploy from OpsCenter, or manually:
# On the leader server, copy the binary:
scp -P 22 /opt/fusebox/bin/fusebox root@<rebuilt-server-wg-ip>:/opt/fusebox/bin/fusebox
ssh -p 22 root@<rebuilt-server-wg-ip> "chown -R fusebox:fusebox /opt/fusebox/bin && systemctl restart fusebox"
```

### Start project VMs

Once Fusebox is running, deploy all project VMs via OpsCenter (trigger redeploy for each project), or manually:

```bash
# From OpsCenter UI: go to each project → Deploy → select the rebuilt server
# Or use the bootstrap playbook for initial deploy:
ansible-playbook -i inventories/production/hosts.yml playbooks/bootstrap-vms.yml
```

### Verify services

```bash
# Check Patroni cluster
ssh -p 22 root@<server> "patronictl -c /etc/patroni/patroni.yml list"

# Check Fusebox cluster
ssh -p 22 root@<server> "fusebox-ctl status"

# Check all VMs running
ssh -p 22 root@<server> "fusebox-ctl list"

# Check firewall
ssh -p 22 root@<server> "ufw status verbose"

# Check cluster networks
ssh -p 22 root@<server> "ip link show type bridge | grep br-"
```

## Manual Replica Recovery

If you need to recover just the PostgreSQL replica (e.g., after replication broke):

```bash
ansible-playbook -i inventories/production/hosts.yml playbooks/recover-replica.yml \
  -e replica=server1 -e leader=server2
```

Or manually:

```bash
# 1. Stop Patroni on the broken replica
systemctl stop patroni

# 2. Wipe PostgreSQL data
rm -rf /var/lib/postgresql/16/main/*

# 3. Stream base backup from leader
PGPASSWORD="<replication_password>" pg_basebackup \
  -h <leader_wg_ip> -U replication \
  -D /var/lib/postgresql/16/main \
  -Fp -Xs -P -R --checkpoint=fast

# 4. Fix ownership
chown -R postgres:postgres /var/lib/postgresql/16/main

# 5. Get the initialize key from the leader via Patroni REST API
INIT_KEY=$(curl -s http://<leader_wg_ip>:8008/cluster | python3 -c "import sys,json; print(json.load(sys.stdin).get('initialize',''))")

# 6. Patroni with Raft DCS will auto-join — just start it
# (Raft state is stored locally in /var/lib/patroni/raft/)

# 7. Start Patroni
systemctl start patroni

# 8. Verify
patronictl -c /etc/patroni/patroni.yml list
```

## Emergency: Both Servers Down

If both servers are down and you need to bootstrap from scratch:

```bash
# 1. Pick one server as the bootstrap node
# 2. Run site.yml on that server alone:
ansible-playbook -i inventories/production/hosts.yml playbooks/site.yml \
  --limit server1

# 3. Create databases:
ansible-playbook -i inventories/production/hosts.yml playbooks/create-databases.yml \
  -e db_target_host=server1

# 4. Rebuild the second server:
ansible-playbook -i inventories/production/hosts.yml playbooks/rebuild-server.yml \
  --limit server2 -e leader=server1

# 5. Deploy applications via bootstrap-vms.yml
```

## Network Reference

| Service | Port | Interface |
|---------|------|-----------|
| SSH | 22 | Public |
| WireGuard | 51820 | Public |
| HTTP | 80 | Public |
| HTTPS | 443 | Public |
| PostgreSQL | 5432 | WireGuard (wg0) |
| PgBouncer | 6432 | localhost + bridge |
| Patroni API | 8008 | WireGuard |
| HAProxy | 80/443 | Public |
| Fusebox HTTP | 9090 | fc-bridge (172.20.0.1) |
| Fusebox BEAM | 9200-9210 | WireGuard + br-mgmt |
| VictoriaLogs | 9428 | WireGuard |
| VXLAN | 4789/udp | WireGuard |
