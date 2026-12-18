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

Your inventory, group_vars and vault live in your private fork of
`ops-center-mgmt`, never in this repository. `inventories/example/` is the
template to copy from.

1. Create your inventory from the example, in your private mgmt copy
   (assumed below to sit next to this checkout):
   ```bash
   cd ../ops-center-mgmt
   scripts/new-inventory.sh ../ops-center production
   # Edit ansible/inventories/production/hosts.yml and group_vars/*.yml
   # Generate WireGuard keys:
   wg genkey | tee >(wg pubkey)
   # Private keys go in group_vars/vault.yml, public keys in hosts.yml
   ansible-vault encrypt ansible/inventories/production/group_vars/vault.yml
   ```

2. Where playbooks read variables: Ansible loads the inventory's
   `group_vars/` for the hosts' groups as usual. Playbooks that load a vars
   file by name (`all.yml`, `vault.yml`, `postgres.yml`, `compute.yml`) take it
   from `ops_vars_dir`, which defaults to `<inventory directory>/group_vars`.
   Keep the files next to your inventory and nothing else is needed;
   otherwise pass `-e ops_vars_dir=/path/to/group_vars`.

3. Decide external access (`external_access` in `group_vars/all.yml`,
   required): the public SSH port, the networks allowed to reach it
   (`sources`: CIDRs or `["any"]`) and optional port knocking. Every host
   role reads it: sshd, both firewall profiles, fail2ban. Safety nets:
   - onboarding refuses an empty or invalid policy;
   - a lockout guard refuses a policy that excludes the machine running
     Ansible;
   - a firewall change that blocks a fresh SSH login is rolled back
     automatically;
   - moving the port requires `-e ssh_transition_port=<current port>` for one
     run.

   With knocking enabled, the sequence lives in the vault
   (`vault_ssh_knock_sequence`). People and Ansible knock with
   `scripts/ssh-knock.sh`: export `OPS_SSH_KNOCK` and set the ProxyCommand
   shown in the example `all.yml`. Knocking reduces noise; it is not
   authentication.

4. Provision servers (run playbooks from `infrastructure/`, where
   `ansible.cfg` sets the roles path):
   ```bash
   cd ../ops-center/infrastructure
   ansible-playbook -i ../../ops-center-mgmt/ansible/inventories/production/hosts.yml playbooks/site.yml
   ```

5. Deploy projects:
   ```bash
   # Deploy all projects
   ansible-playbook -i ../../ops-center-mgmt/ansible/inventories/production/hosts.yml playbooks/deploy-all.yml
   
   # Deploy single project
   ansible-playbook -i ../../ops-center-mgmt/ansible/inventories/production/hosts.yml playbooks/deploy-project.yml -e project=ops_center
   ```

6. Rolling deploy:
   ```bash
   ansible-playbook -i ../../ops-center-mgmt/ansible/inventories/production/hosts.yml playbooks/rolling-deploy.yml -e project=other_app
   ```

7. Maintenance mode:
   ```bash
   # Drain server1
   ansible-playbook -i ../../ops-center-mgmt/ansible/inventories/production/hosts.yml playbooks/maintenance.yml -e target=server1 -e state=drain
   
   # Perform maintenance...
   
   # Bring back online
   ansible-playbook -i ../../ops-center-mgmt/ansible/inventories/production/hosts.yml playbooks/maintenance.yml -e target=server1 -e state=ready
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
5. Start new VM on server1
6. Wait for health check to pass
7. Repeat for server2

## Maintenance Mode

1. Disable HAProxy backends for this server's services
2. Wait for existing connections to drain
3. Stop all VMs
5. Server can be taken offline
6. When ready, restart VMs (Fusebox re-enables HAProxy backends)

## Monitoring

- HAProxy stats: http://server:8080/stats
- Patroni API: http://server:8008
- Fusebox: `fusebox-ctl status`
