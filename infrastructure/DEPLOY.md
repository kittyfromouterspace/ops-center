# Production Deployment Guide

<!-- Pipeline verified: 2026-04-07 -->
Complete guide for deploying the Ops Center infrastructure to production servers.

## Infrastructure Status

All services have been successfully deployed and are running on two production servers:

### Deployed Components
- **WireGuard Mesh VPN**: Secure private network between servers (10.80.0.0/16)
- **HAProxy**: Reverse proxy and load balancer
- **PostgreSQL + Patroni**: High-availability database cluster (Raft DCS)
- **PgBouncer**: Connection pooling for efficient database connections
- **Fusebox**: BEAM-native host daemon for VM management
- **ops_center**: Phoenix application running in Firecracker VMs

## Accessing Services

### ops_center Application
- **Direct**: http://203.0.113.11:4000
- **Via Domain**: https://ops-center.example.com (requires Cloudflare DNS setup)

### Management Interfaces
- **HAProxy Stats**: http://203.0.113.11:8080/stats (server1 only)
- **Patroni API**: http://server:8008/cluster
- **PostgreSQL**: `localhost:6432` (via PgBouncer)

## Health Checks

All services have health checks configured:
- ops_center: HTTP health check at `/health` endpoint
- PostgreSQL: Patroni health check at port 8008
- HAProxy: Backend configuration managed by Fusebox

## DNS Setup (Cloudflare)

Before the domain works, you need to configure DNS:

### Option 1: Simple DNS (Recommended for initial setup)
1. Log into Cloudflare dashboard
2. Go to your domain `example.com`
3. Add two A records:
   - **Type**: A
   - **Name**: `ops-center`
   - **Content**: `203.0.113.11`
   - **TTL**: Auto or 5 minutes
   
   - **Type**: A
   - **Name**: `ops-center`
   - **Content**: `203.0.113.12`
   - **TTL**: Auto or 5 minutes

### Option 2: Full DNS (For production use)
1. Create an A record for each server IP
2. Configure CNAME flattening for high availability
3. Set up Cloudflare's SSL/TLS:
   - Go to SSL/TLS tab in Cloudflare
   - Enable "Full" mode for maximum security
   - Or use "Flexible" mode to save certificates

### Verify DNS
```bash
dig +short ops-center.example.com
curl -I http://ops-center.example.com/health
```

## Verification

### Check Service Status
```bash
# SSH into server1
ssh root@203.0.113.11

# Check all services
systemctl status wireguard
systemctl status haproxy
systemctl status patroni
systemctl status pgbouncer
systemctl status fusebox

# Check logs
journalctl -u fusebox -f
```

### Test Database Connectivity
```bash
# From server1
psql -h localhost -p 6432 -U ops_center -d ops_center
```

### Test HAProxy Service Discovery
```bash
# Check HAProxy configuration
haproxy -c -f /etc/haproxy/haproxy.cfg

# Check HAProxy stats
curl -s http://localhost:8080/stats
```

## Troubleshooting

### View Application Logs
```bash
journalctl -u ops_center -n 100
```

### Check WireGuard Connectivity
```bash
# From server1, ping server2 via WireGuard
ping 10.80.2.1

# Check WireGuard status
wg show
```

### Check Patroni Cluster Status
```bash
# From any server
patronictl list
patronictl topology
```

### Restart Services
```bash
# Restart a specific service
sudo systemctl restart fusebox

# Restart all services on a server
sudo systemctl restart wireguard haproxy patroni pgbouncer fusebox
```

## Security Notes

- **Firewall**: Ensure ports 80, 443, 4000, 51820, 8008, 6432 are accessible as needed
- **WireGuard**: Private network traffic is encrypted
- **Database**: Accessible only via localhost:6432 (PgBouncer)
- **Secrets**: All stored in `infrastructure/group_vars/vault.yml`
- **SSH**: Root access required for deployment

## Backup and Maintenance

### Database Backups
Database backups run directly on the bare metal host via systemd timer (`db-backup.timer`),
not from the application VMs. All PostgreSQL databases are auto-discovered and dumped daily.

- **Schedule**: 02:00 UTC daily (5min random jitter)
- **Local**: `/var/backups/postgres/*.sql.gz` — kept 7 days
- **Offsite**: Tarsnap encrypted archives — 7 daily, 4 weekly, 12 monthly
- **Status**: `/var/backups/postgres/last-backup.json` (read by OpsCenter)
- **Logs**: `/var/log/db-backup/`

```bash
# Manual backup
ssh root@203.0.113.11 db-backup

# Check status
ssh root@203.0.113.11 cat /var/backups/postgres/last-backup.json

# Deploy backup system
ansible-playbook -i inventories/production/hosts.yml playbooks/deploy-backups.yml
```

See `runbooks/database-backups.md` for restore procedures and troubleshooting.

### Updates
To update the infrastructure:
1. Update the codebase locally
2. Run: `ansible-playbook -i inventories/production/hosts.yml playbooks/initial-setup.yml`

To update only ops_center:
```bash
ansible-playbook -i inventories/production/hosts.yml playbooks/initial-setup.yml --limit server1 --tags ops_center
```

## Future Improvements

### Recommended Next Steps
1. **GitHub-based Deployment**: Set up GitHub Actions for automated deployments
2. **Monitoring**: Add Prometheus/Grafana for monitoring
3. **Firecracker**: Enable Firecracker for isolated build environments
4. **SSL Certificates**: Configure Let's Encrypt or use Cloudflare's origin certificates
5. **Log Aggregation**: Set up centralized logging (ELK, Loki, etc.)

### Optional Components (Not deployed yet)
- Firecracker VMs for isolated builds
- Build container images
- Additional applications (other_app, project_a)

## Configuration Files

Key configuration files:
- `infrastructure/inventories/production/hosts.yml` - Server inventory
- `infrastructure/group_vars/all.yml` - Global variables
- `infrastructure/group_vars/vault.yml` - Secrets (DO NOT COMMIT)
- `infrastructure/group_vars/postgres.yml` - Database configuration
- `infrastructure/playbooks/initial-setup.yml` - Main deployment playbook
- `infrastructure/ansible.cfg` - Ansible configuration

## Support

For issues or questions:
1. Check application logs: `journalctl -u fusebox`
2. Check service health: `systemctl status <service>`
3. Check HAProxy config: `haproxy -c -f /etc/haproxy/haproxy.cfg`
4. Check Patroni status: `patronictl topology`
