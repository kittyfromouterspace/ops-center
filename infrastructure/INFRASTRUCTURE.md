# Infrastructure Documentation

**Last Updated:** 2026-12-18 (v1.1.0 docs pass; inventory below is the generic example fleet — real hostnames/IPs live in the operator's mgmt fork)
**Managed By:** Ansible  
**Location:** `infrastructure/`

---

## Overview

The ops_center infrastructure is a two-tier fleet (project `fleet-host-classes-2026`):
**core infrastructure** (`core` = `compute` + `db_voters`) on the WireGuard mesh,
plus **project nodes** (off-mesh, project-owned) — providing a cloud platform with
Firecracker-based VMs, PostgreSQL clustering, service discovery, and centralized logging.

---

## Server Inventory

**Core infrastructure** (on the WireGuard mesh, OpsCenter-managed):

| Server | Class | Public IP | WireGuard IP | Role | SSH Port |
|--------|-------|-----------|--------------|------|----------|
| server1 | compute | 203.0.113.11 | 10.80.1.1 | Firecracker host; PG primary | 22 |
| server2 | compute | 203.0.113.12 | 10.80.2.1 | Firecracker host; PG replica; build server | 22 |
| server3 | db_voter | 203.0.113.13 | 10.80.3.1 | raft voter + backups (no Firecracker, no failover) | 22 |

**Project nodes** (off-mesh, owned by one project) are optional extras — see
`inventories/production/hosts.yml` in your mgmt fork. Hostnames are `serverN`:
per-server IPs derive from the ordinal (WG `10.80.N.1`, fc-bridge
`172.20.N.1`) via `OpsCenter.Topology`; see `docs/infrastructure.md`
(Servers) for the host-type model.

---

## Network Architecture

### WireGuard VPN Mesh

Encrypted server-to-server communication on UDP port 51820.

- **Network:** 10.80.0.0/16
- **Purpose:** Secure inter-server communication
- **Status:** Active on all servers

### Firecracker Bridge Networks

| Network | Purpose | CIDR |
|---------|---------|------|
| fc-bridge | Primary VM network | 172.20.0.0/24 |
| Project bridges | Per-project isolation | 10.10.X.0/24 |

### Port Exposure

| Port | Service | Exposure | Status |
|------|---------|----------|--------|
| 22 | SSH | Public | OPEN (with fail2ban + hardening) |
| 80 | HTTP | Public | OPEN (HAProxy) |
| 443 | HTTPS | Public | OPEN (HAProxy) |
| 5432 | PostgreSQL | Internal | CLOSED |
| 9090 | Fusebox | Internal | CLOSED |
| 9428 | VictoriaLogs | Localhost | CLOSED |
| 51820 | WireGuard | WireGuard peers | Per-interface |

---

## Services

### Bare Metal Services (server1/server2)

| Service | Port | Bind Address | Purpose |
|---------|------|--------------|---------|
| PostgreSQL (Patroni) | 5432 | 127.0.0.1, WireGuard IP | Database |
| PgBouncer | 6432 | 127.0.0.1, 172.20.0.1 (bridge) | Connection pooling |
| HAProxy | 80, 443 | 0.0.0.0 | Reverse proxy / TLS |
| VictoriaLogs | 9428 | 127.0.0.1 | Log aggregation |
| Fusebox | 9090 | bridge IP (firewalled) | VM management (BEAM native) |

### Periodic Tasks

| Task | Schedule | Purpose |
|------|----------|---------|
| db-backup | Daily | pg_dump to Tarsnap |
| prebake-images | Daily | Rebuild VM images |

---

## Security

### Implemented Measures

- **fail2ban** - SSH brute-force protection (5 max retries, 1hr ban)
- **SSH hardening** - `/etc/ssh/sshd_config.d/99-hardening.conf` with:
  - PasswordAuthentication no
  - PubkeyAuthentication yes
  - MaxAuthTries 3
  - X11Forwarding no
  - AllowTcpForwarding no
  - PermitTunnel no
- **Firewall** - iptables DROP rules for internal services
- **VM isolation** - Bridge-to-bridge routing blocked
- **VXLAN protection** - External injection blocked
- **fc-hostd auth** - Bearer token required, constant-time compare

### Bind Address Restrictions

| Service | Previous | Current |
|---------|----------|---------|
| PostgreSQL | 0.0.0.0 | 127.0.0.1, WireGuard IP |
| VictoriaLogs | 0.0.0.0 | 127.0.0.1 only |
| Fusebox | 0.0.0.0 | Firewalled to internal nets |

---

## Ansible Structure

```
infrastructure/
├── ansible.cfg
├── inventories/
│   └── production/
│       ├── hosts.yml
│       └── group_vars/
│           └── servers.yml
├── group_vars/
│   ├── all.yml
│   └── vault.yml (encrypted)
├── playbooks/
│   └── site.yml
└── roles/
    ├── common/
    ├── fusebox/
    ├── pgbouncer/
    ├── patroni/
    ├── firecracker/
    ├── podman/
    ├── haproxy/
    ├── victorialogs/
    ├── wireguard/
    ├── ssh_hardening/    # Created April 2026
    ├── fail2ban/         # Created April 2026
    └── firewall/         # Created April 2026
```

---

## Managing Infrastructure

### Run Ansible Playbook

```bash
cd infrastructure
ANSIBLE_VAULT_PASSWORD_FILE=.vault-password rtk ansible-playbook -i ../../ops-center-mgmt/ansible/inventories/production/hosts.yml playbooks/site.yml
```

### Security Updates Only

```bash
ANSIBLE_VAULT_PASSWORD_FILE=.vault-password rtk ansible-playbook -i ../../ops-center-mgmt/ansible/inventories/production/hosts.yml playbooks/site.yml --tags security,firewall
```

### Check Service Status

```bash
# SSH to server
ssh -i ~/.ssh/id_ed25519 root@203.0.113.11

# Check services
systemctl status patroni fusebox victorialogs haproxy fail2ban

# Check ports
ss -tlnp | grep -E '5432|9090|9428'

# Check firewall
iptables -L INPUT -n | grep -E 'DROP|ACCEPT'
```

### Verify Security Fixes

```bash
# From external network, verify internal services are closed
for port in 5432 9090 9428; do
  timeout 1 bash -c "echo >/dev/tcp/203.0.113.11/$port" 2>/dev/null \
    && echo "VULN: $port OPEN" || echo "OK: $port CLOSED"
done
```

---

## Security Audit

Full audit report: `infrastructure/SECURITY_AUDIT.md`

Key findings from April 2026 audit:

| Finding | Severity | Status |
|---------|----------|--------|
| PostgreSQL public exposure | CRITICAL | FIXED |
| Consul API public exposure | CRITICAL | N/A (service removed) |
| VictoriaLogs public exposure | HIGH | FIXED |
| fc-hostd public exposure | HIGH | FIXED |
| No fail2ban | HIGH | FIXED |
| No SSH hardening | MEDIUM | FIXED |

---

## Runbooks

- `infrastructure/runbooks/host-services.md` - Service management
- `infrastructure/runbooks/vm-management.md` - VM operations
- `infrastructure/runbooks/troubleshooting.md` - Common issues
- `infrastructure/runbooks/database-backups.md` - Backup procedures
- `infrastructure/runbooks/build-and-deploy.md` - CI/CD
