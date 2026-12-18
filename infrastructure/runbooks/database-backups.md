# Database Backups Runbook

## Overview

Database backups run directly on the bare metal host (not in VMs) via a systemd timer.
All PostgreSQL databases are automatically discovered and backed up.

**Backup host (as of 2026-06-13): `server3`, the Patroni witness/replica.** It is a
full streaming replica, so `pg_dump` runs locally and offloads the leader, and it
is always present (the quorum anchor). Because it is `nofailover` (never leader),
its inventory sets `db_backup_tarsnap_leader_only: false` so it uploads to Tarsnap
**every run** — the core-server default (`true`) only uploads when the host is the
Patroni leader, which would mean server3 never uploads. server3 is the **sole**
Tarsnap uploader, so there is no concurrent-writer race on the shared key. Apply
with `ansible-playbook -i inventories/witness/hosts.yml playbooks/deploy-backups.yml`.
(Trap: when the Patroni leader moved during the cutover, the old leader-gated
timers on server1/2 — now replicas — stopped uploading and the new leader had no
timer, so offsite backups silently lapsed. The dedicated server3 uploader fixes
that class of gap.)

**Components:**
- `/usr/local/bin/db-backup` — backup script (pg_dump + tarsnap)
- `/etc/db-backup/db-backup.env` — configuration
- `db-backup.timer` — systemd timer (daily at 02:00 UTC, 5min jitter)
- `/var/backups/postgres/` — local dump storage
- `/etc/tarsnap/tarsnap.key` — Tarsnap encryption key
- `/var/backups/postgres/last-backup.json` — status file (read by OpsCenter)

**Retention:**
- Local: 7 days of `.sql.gz` files
- Tarsnap: 7 daily, 4 weekly, 12 monthly archives

## Backup staging volume (server3, 2026-08-25)

`/var/backups/postgres` on server3 is a **dedicated 50 GB the hosting provider volume**
(`server3-backup`, `/dev/disk/by-id/scsi-0HC_Volume_106699717`), not root-fs
space. The 38 GB root hit 90% carrying both the PG17 replica (~13 GB) and the
7-day dump set (~14 GB, ~2 GB/day); the volume takes the staging dir so the
designed local-restore window survives fleet DB growth.

Declared in Ansible: `host_vars/server3.yml` sets `db_backup_volume_device`,
and the `db_backup` role formats (only if unformatted) and fstab-mounts the
device at `db_backup_dir` with `nofail` — a detached volume must not block
boot; the host then backs up to the root fs and `host_storage_pressure` says
why. **Data migration onto a freshly attached volume is manual** (the role
never moves data):

```bash
systemctl stop db-backup.timer
rsync -aHAX /var/backups/postgres/ /mnt/HC_Volume_<id>/
# verify the copy, then:
rm -rf /var/backups/postgres/*   # frees the root fs; volume still holds the data
ansible-playbook playbooks/deploy-backups.yml --limit server3   # mounts volume at /var/backups/postgres
systemctl start db-backup.timer
```

the hosting provider's attach-time automount entry (`/mnt/HC_Volume_<id>` in fstab) is
removed by the role — one device, one mountpoint.

## Tarsnap cost: dedup and schema-only telemetry (2026-11-07)

- **What was wrong.** Each nightly archive is a set of gzipped `pg_dump`s.
  Plain gzip output changes almost entirely when a little of the input changes,
  so Tarsnap deduplicated nothing between nights. On 2026-11-07, `tarsnap
  --print-stats` showed 34 GB stored, all of it "unique", and every night
  uploaded about 3.4 GB of new data. The archive had grown from 156 MB in June.
- **Fix 1, `gzip --rsyncable`.** With it, unchanged stretches of a dump
  compress to identical bytes, so Tarsnap stores them once. The first night
  after the change still uploads a full copy, because there's no rsyncable
  baseline yet. From the second night, expect a small fraction.
- **Fix 2, schema-only telemetry.** The tables in
  `db_backup_exclude_table_data` are dumped without their rows (the schema is
  kept, so a restore creates them empty). They're telemetry and logs that are
  re-collected continuously and never restored:
  - `ops_center`: `metrics`, `replica_usage_samples`, `public_endpoint_status`
  - `coding_agent_memory`: `session_events`

  Together they're about 5 GB of rows per night. This applies to the local
  copies too.
- **What a restore loses because of this:**
  - `metrics`, `public_endpoint_status`, `session_events`: the history only.
    They refill from live data within minutes.
  - `replica_usage_samples`: the **current month's** raw samples. Closed
    months are kept as per-project totals in `project_usage_months` (B-2567,
    written before any raw row is deleted), which IS backed up. So cost
    allocation for past months survives a restore, but the month in progress
    starts again from the restore point.
- **To check the effect:** compare `tarsnap --print-stats -f <archive>` for
  two consecutive nights. The "unique" figure of the newer archive should be
  much smaller than its total.

## Check Backup Status

```bash
# Timer status and next run time
systemctl status db-backup.timer

# Last run result
systemctl status db-backup.service

# Status file (JSON, read by OpsCenter)
cat /var/backups/postgres/last-backup.json

# List local backups
ls -lh /var/backups/postgres/*.sql.gz

# List Tarsnap archives
tarsnap --keyfile /etc/tarsnap/tarsnap.key --cachedir /var/cache/tarsnap --list-archives

# Recent backup logs
ls -lt /var/log/db-backup/ | head -5
cat /var/log/db-backup/$(ls -t /var/log/db-backup/ | head -1)
```

## Run Manual Backup

```bash
# Run immediately (as root on the database host)
db-backup

# Or via systemd (logs go to journal)
systemctl start db-backup.service
journalctl -u db-backup.service --since "5 min ago" --no-pager
```

## Restore from Local Backup

```bash
# List available backups
ls -lh /var/backups/postgres/*.sql.gz

# Restore a specific database (drops and recreates)
gunzip -c /var/backups/postgres/<db>_<timestamp>.sql.gz | sudo -u postgres psql -d <db>

# Or drop and recreate first for a clean restore
sudo -u postgres dropdb --if-exists <db>
sudo -u postgres createdb -O <owner> <db>
gunzip -c /var/backups/postgres/<db>_<timestamp>.sql.gz | sudo -u postgres psql -d <db>
```

## Restore from the local ZFS replica (server5 only, B-852) — FASTEST

server5 replicates `rpool/postgres` to `cold/backups/postgres` twice daily
(05:20 / 17:20, `zfs-replicate.timer`). That copy is on the **other physical
disk**, so it survives losing the NVMe mirror, and restoring it is a clone rather
than a download.

**This is not a substitute for Tarsnap.** A same-host copy dies with the host.
Order of preference: this (minutes) → local dump (below) → Tarsnap (offsite, the
disaster copy).

Only server5 has it — it is the only host with a second physical disk, so it is
the only host where a same-host copy means anything (see B-852).

### Why the copy is trustworthy

The snapshot is atomic across all of PostgreSQL: the data directory and `pg_wal`
are in ONE dataset and there are zero non-default tablespaces. Restoring gives
PostgreSQL a crash-consistent image, which it recovers from by replaying WAL
exactly as it would after a power cut.

`zfs-replicate` re-checks both facts on **every run** and refuses rather than
taking a snapshot that only looks like a backup. If a tablespace is ever added,
or `pg_wal` moved to its own dataset, the job will fail loudly — that failure is
the signal, do not work around it.

### What is there

```
zfs list -t snapshot -o name,creation cold/backups/postgres   # available points
zfs list -o name,used,canmount cold/backups/postgres
```

`canmount=noauto` is deliberate: it is a restore SOURCE, not a running directory.
A second PostgreSQL datadir mounted live on the same host invites two postmasters
or a confused operator.

### Inspect without touching it

```
zfs set mountpoint=/mnt/pgrestore cold/backups/postgres
zfs mount cold/backups/postgres
ls /mnt/pgrestore/17/main/PG_VERSION
# ... when done:
zfs umount cold/backups/postgres
zfs set mountpoint=/var/backups/zfs/postgres cold/backups/postgres
zfs set canmount=noauto cold/backups/postgres
```

### Restore

**Patroni owns this node.** Stop it first or it will fight you, and be clear
whether this node is the leader — restoring an old copy onto a leader and letting
it re-form the cluster is how you lose the writes that happened since the
snapshot.

```
patronictl -c /etc/patroni/patroni.yml list        # who is leader RIGHT NOW?
systemctl stop patroni                             # on the node being restored

# Clone the chosen snapshot to a working dataset (leaves the backup intact):
zfs clone cold/backups/postgres@zrep-<TS> cold/restore-<TS>
zfs set mountpoint=/mnt/pgrestore cold/restore-<TS>

# Move the live datadir aside rather than deleting it — you may want it back.
mv /var/lib/postgresql/17/main /var/lib/postgresql/17/main.pre-restore
cp -a /mnt/pgrestore/17/main /var/lib/postgresql/17/
chown -R postgres:postgres /var/lib/postgresql/17/main

systemctl start patroni
```

Watch PostgreSQL's log for the recovery: it will replay WAL and announce a
consistent recovery state. If this node was NOT the leader, Patroni will
re-sync it from the leader anyway, which is usually what you want — in that case
`patronictl reinit` is simpler than this procedure.

Clean up the clone (`zfs destroy cold/restore-<TS>`) once you are satisfied; a
clone holds its origin snapshot alive and will block pruning.

## Restore from Tarsnap

```bash
# List archives
tarsnap --keyfile /etc/tarsnap/tarsnap.key --cachedir /var/cache/tarsnap --list-archives | sort

# Extract an archive to /tmp
cd /tmp
tarsnap --keyfile /etc/tarsnap/tarsnap.key --cachedir /var/cache/tarsnap \
  -x -f db-all-full-<timestamp>

# Files land in /tmp/var/backups/postgres/<db>_<timestamp>.sql.gz
ls /tmp/var/backups/postgres/

# Restore
gunzip -c /tmp/var/backups/postgres/<db>_<timestamp>.sql.gz | sudo -u postgres psql -d <db>
```

## Troubleshooting

### Backup timer not running

```bash
# Check timer is enabled
systemctl is-enabled db-backup.timer

# Re-enable if needed
systemctl enable --now db-backup.timer

# Check for errors
journalctl -u db-backup.timer --since "1 day ago" --no-pager
```

### Tarsnap upload fails

```bash
# Test Tarsnap connectivity
tarsnap --keyfile /etc/tarsnap/tarsnap.key --cachedir /var/cache/tarsnap --list-archives

# Check key exists and permissions
ls -la /etc/tarsnap/tarsnap.key
# Should be: -rw------- 1 root root

# Rebuild cache if corrupted
rm -rf /var/cache/tarsnap
mkdir -p /var/cache/tarsnap
tarsnap --keyfile /etc/tarsnap/tarsnap.key --cachedir /var/cache/tarsnap --fsck
```

### pg_dump fails for a database

```bash
# Check database exists
sudo -u postgres psql -c "SELECT datname FROM pg_database WHERE datistemplate = false"

# Check Patroni is running and this node is primary
patronictl list

# Test pg_dump manually
sudo -u postgres pg_dump --no-owner --no-acl --clean --if-exists -d <db> | head -20
```

### Disk space low

```bash
# Check backup dir size
du -sh /var/backups/postgres/

# Force cleanup of old backups
find /var/backups/postgres/ -name '*.sql.gz' -mtime +3 -delete

# Check Tarsnap cache size
du -sh /var/cache/tarsnap/
```

## Ansible Deployment

```bash
# Deploy or update backup system on all servers
cd infrastructure
ansible-playbook -i inventories/production/hosts.yml playbooks/deploy-backups.yml

# Or as part of full core deploy
ansible-playbook -i inventories/production/hosts.yml playbooks/deploy-core.yml --tags db_backup
```

## Configuration

Edit `/etc/db-backup/db-backup.env` or change defaults in `infrastructure/roles/db_backup/defaults/main.yml`:

| Variable | Default | Description |
|----------|---------|-------------|
| `BACKUP_DIR` | `/var/backups/postgres` | Local dump storage |
| `LOCAL_RETENTION_DAYS` | `7` | Days to keep local dumps |
| `TARSNAP_ENABLED` | `true` | Upload to Tarsnap |
| `TARSNAP_KEYFILE` | `/etc/tarsnap/tarsnap.key` | Tarsnap key path |
| `TARSNAP_CACHEDIR` | `/var/cache/tarsnap` | Tarsnap cache dir |
| `TARSNAP_RETENTION_DAILY` | `7` | Days of daily archives |
| `TARSNAP_RETENTION_WEEKLY` | `4` | Weeks of weekly archives |
| `TARSNAP_RETENTION_MONTHLY` | `12` | Months of monthly archives |

## Tarsnap Key Management

The Tarsnap key is critical — if lost, archived backups cannot be decrypted.

- Production key: `/etc/tarsnap/tarsnap.key` on both servers
- Ansible deploys from `vault_tarsnap_key` variable in `vault.yml`
- Keep an offline copy of the key in a secure location

## Pre-migrate ZFS snapshot + rollback (B-183)

On root-on-ZFS hosts (B-163) the PG data lives on its own dataset
`rpool/postgres` (→ `/var/lib/postgresql`). Before any deploy that could run a
schema migration, the reconciler actuator (`Actuators.Fusebox.apply_version`,
DB-having projects only) RPCs the **Patroni leader's** fusebox to cut
`rpool/postgres@premigrate-<slug>-<hash>-<ts>` via
`Fusebox.Zfs.snapshot_with_retention/4` (newest 10 kept). It is best-effort and
**never blocks the deploy** — a non-ZFS host, unreachable leader, or no-DB
project skips cleanly. Snapshots are nearly free on CoW.

This is the one-command revert B-103 lacked (it only *detects* migration lag).

### List the snapshots (on the leader)

```bash
# leader = the streaming primary; find it via the cluster_status MCP tool or:
ssh -p 22 root@<leader> "zfs list -t snapshot -o name,creation -s creation -d 1 rpool/postgres | grep premigrate"
```

### Rollback drill (a bad migration)

⚠️ `zfs rollback` reverts the WHOLE `rpool/postgres` dataset to the snapshot —
it discards ALL DB writes since the snapshot (every project's DB shares this one
PG cluster), and `-r` destroys any snapshots newer than the target. Use only for
a genuinely-bad migration with no forward fix, and **pause the reconciler first**
so it doesn't redeploy onto the rolled-back schema.

```bash
# On the LEADER host, as root:
# 1. Pause the affected project's reconciler (ops_center): ProjectIntent.paused=true
#    (or pause_project via the MCP) so it won't re-migrate.
# 2. Stop Patroni so PG is quiescent (do NOT just stop postgres — Patroni would
#    restart/refuse). On a 3-node cluster, rolling back the leader's data then
#    bringing it back will trigger a re-sync of replicas from it.
systemctl stop patroni
# 3. Roll the dataset back to the pre-migrate snapshot (-r drops newer snapshots):
zfs rollback -r rpool/postgres@premigrate-<slug>-<hash>-<ts>
# 4. Start Patroni; confirm it comes back as leader and replicas re-stream:
systemctl start patroni
patronictl -c /etc/patroni/patroni.yml list   # all members streaming, one leader
# 5. Pin the project back to the last-good artifact, then unpause.
```

For point-in-time recovery beyond the snapshot window, use the Tarsnap/local
dump restore above. The ZFS snapshot is the *fast deploy-window* net, not a
substitute for off-box backups (pairs with B-185 `zfs send` for DR).
