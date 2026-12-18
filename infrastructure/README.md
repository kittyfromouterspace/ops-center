---
# Ops Center Infrastructure

This directory contains Ansible playbooks for deploying the unified infrastructure
 with Firecracker-based VMs for Elixir/Phoenix projects.

## Architecture

```
┌─────────────────────────────────────────────────────────────────────┐
│                     CLOUDFLARE (DNS + DDoS)                         │
│              Round-robin to both server IPs                         │
│              Failover if one goes down                              │
└─────────────────────────────────────────────────────────────────────┘
                              │
              ┌───────────────┴───────────────┐
              ▼                               ▼
┌─────────────────────────────┐   ┌─────────────────────────────┐
│        SERVER 1               │   │        SERVER 2             │
│                             │   │                             │
│  HAProxy ◄────────────────────┼───┼─► HAProxy                  │
│  (routes to local VMs)       │   │  (routes to local VMs)       │
│                             │   │                             │
│  ┌─────────────────────┐    │   │  ┌─────────────────────┐    │
│  │ other_app_1  │    │   │  │ other_app_2  │    │
│  │ ops_center_1        │    │   │  │ ops_center_2        │    │
│  │ project_a_1         │    │   │  │ project_a_2         │    │
│  │ build_container     │    │   │  │                     │    │
│  └─────────────────────┘    │   │  └─────────────────────┘    │
│                             │   │                             │
│  PostgreSQL ◄────────────────┼───┼─► PostgreSQL (replica)      │
│  (Primary via Patroni/Raft)  │   │  (Hot standby)              │
│                             │   │                             │
│  Fusebox ◄───────────────────┼───┼─► Fusebox                     │
│  (BEAM VM management)        │   │  (BEAM VM management)        │
│                             │   │                             │
└─────────────────────────────┘   └─────────────────────────────┘
```

## Quick Start

1. Configure secrets:
   ```bash
   cd infrastructure
   cp group_vars/vault.yml.example group_vars/vault.yml
   # Edit vault.yml with your secrets
   ansible-vault encrypt group_vars/vault.yml
   ```

2. Update inventory:
   ```bash
   # Edit inventories/production/hosts.yml with your server IPs
   # Generate WireGuard keys:
   wg genkey | tee >(wg pubkey)
   # Add private keys to vault.yml, public keys to hostvars
   ```

3. Provision servers:
   ```bash
   ansible-playbook -i inventories/production/hosts.yml playbooks/site.yml
   ```

4. Deploy projects:
   ```bash
   # Deploy all projects
   ansible-playbook -i inventories/production/hosts.yml playbooks/deploy-all.yml
   
   # Deploy single project
   ansible-playbook -i inventories/production/hosts.yml playbooks/deploy-project.yml -e project=ops_center
   ```

5. Rolling deploy:
   ```bash
   ansible-playbook -i inventories/production/hosts.yml playbooks/rolling-deploy.yml -e project=other_app
   ```

6. Maintenance mode:
   ```bash
   # Drain server1
   ansible-playbook -i inventories/production/hosts.yml playbooks/maintenance.yml -e target=server1 -e state=drain
   
   # Perform maintenance...
   
   # Bring back online
   ansible-playbook -i inventories/production/hosts.yml playbooks/maintenance.yml -e target=server1 -e state=ready
   ```

## Directory Structure

```
infrastructure/
├── inventories/
│   └── production/
│       └── hosts.yml
├── group_vars/
│   ├── all.yml
│   ├── postgres.yml
│   └── vault.yml
├── roles/
│   ├── common/              # Base host setup (Debian 13 / Ubuntu 26.04)
│   ├── wireguard/           # Server-to-server VPN
│   ├── haproxy/             # Load balancer
│   ├── postgresql/          # Database
│   ├── patroni/             # HA/failover
│   ├── pgbouncer/           # Connection pooling
│   ├── db_backup/           # Database backups (pg_dump + Tarsnap)
│   ├── firecracker/         # VM runtime
│   ├── firecracker_image/   # Image builder
│   ├── fusebox/             # BEAM-native host daemon
│   ├── build_container/     # Central build VM
│   └── project/              # Project deployment
├── playbooks/
│   ├── site.yml             # Full provision
│   ├── deploy-project.yml   # Deploy single project
│   ├── rolling-deploy.yml   # Rolling deployment
│   └── maintenance.yml      # Server maintenance
└── templates/
    ├── haproxy/
    ├── patroni/
    └── ...
```

## Project Configuration

Projects are defined in `group_vars/all.yml`:

```yaml
projects:
  ops_center:
    repo: "yourorg/ops_center"
    branch: "main"
    domain: "ops.yourdomain.com"
    database: "ops_center"
    memory_mb: 512
    cpu_units: 1
    health_path: "/health"
```

## Build Container

The build container is a Firecracker VM that runs on server1 with:
- Elixir {{ elixir_version }}
- Erlang {{ erlang_version }}
- Node.js {{ node_version }}
- Git with SSH access to all project repos
- Build artifacts stored in /build/releases/

The build container is always running and accessible via WireGuard at 10.80.1.10.

## Rolling Deployments

1. Build new release on build container
2. Stop VM on server1
3. Wait for connections to drain (30s)
4. Start new VM on server1
5. Wait for health check to pass
6. Repeat for server2

## Maintenance Mode

1. Disable HAProxy backends for this server's services
2. Wait for existing connections to drain
3. Stop all VMs
4. Server can be taken offline
5. When ready, restart VMs (Fusebox re-enables HAProxy backends)

## Monitoring

- HAProxy stats: http://server:8080/stats
- Patroni API: http://server:8008
- Fusebox: `fusebox-ctl status`
