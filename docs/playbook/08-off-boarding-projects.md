# 08 — Off-boarding a Project

**Audience:** an agent (or operator) retiring an Elixir/Phoenix project from the fleet.

**Goal:** at the end, the project leaves no trace in OpsCenter, HAProxy, PgBouncer, Patroni, the Ansible config, or the vault.

**Companion:** this is the exact inverse of [07-adding-projects.md](07-adding-projects.md). Read that first to understand what was created; you are undoing all of it.

**Authority:** [00-principles.md](00-principles.md) and [01-hard-rules.md](01-hard-rules.md). Order of phases is non-negotiable — see "Why order matters" below.

---

## Why order matters

Several previous off-boarding attempts failed because steps were skipped or reordered:

1. **PgBouncer script regenerates every 30 s.** `pgbouncer-leader-update` bakes the database list from the Ansible vault at deploy time. If you remove a project from `databases.ini` by hand without updating the vault and redeploying the script, the entry reappears within 30 seconds.

2. **HAProxy configs are assembled by Fusebox, not written directly.** `/etc/haproxy/haproxy.cfg` is assembled from snippets in `/etc/haproxy/services.d/`. Editing `haproxy.cfg` by hand is overwritten on the next `register_service` call. The correct path is `Fusebox.HAProxy.deregister_service/1`.

3. **`reconciler_decisions` grows large.** The shadow reconciler inserts ~14 rows/minute (one per project×server pair). A project with months of history can accumulate 50 000+ rows. There is no index on `project_id` by default. Create one before the delete or it will be a sequential scan of the entire table, which locks rows long enough to conflict with ongoing inserts.

4. **FK constraints block deletion in the wrong order.** Most child tables (replica_states, project_intents, reconciler_decisions, deployments, vms) use `ON DELETE NO ACTION`. Deleting the `projects` row without clearing children first raises a FK violation. See [Phase 3](#phase-3--remove-from-opscenter-database) for the correct order.

5. **Server off-boarding is a different, more dangerous operation.** Removing a bare-metal `Server` record while it is still listed in Patroni's Raft `partner_addrs` drops Raft below majority quorum and puts PostgreSQL in read-only mode — this took down the cluster on 2026-04-20. This playbook covers **project** off-boarding only. If you need to retire a bare-metal server, read the [2026-04-20 incident write-up](../incidents/2026-04-20-a retired host-removal.md) and the Patroni runbook before touching anything.

---

## Phases at a glance

| Phase | What changes |
|---|---|
| Pre-checks | Confirm infra is healthy before starting |
| 1 | Project paused; reconciler stops acting on it |
| 2 | Running VMs stopped on both servers |
| 3 | OpsCenter database rows deleted (correct FK order) |
| 4 | HAProxy backends removed via Fusebox on both servers |
| 5 | Vault updated: postgresql_databases, postgresql_users, orphaned secrets |
| 6 | Ansible redeployed: PgBouncer script + databases.ini regenerated |
| 7 | PostgreSQL database and user dropped |
| 8 | Ansible group_vars cleaned: project entry, DNAT rules |
| 9 | GitHub deploy key and webhook removed |
| 10 | Verification |

---

## Pre-checks

Run these before starting. Any failure → fix infrastructure first.

```bash
# Both hosts reachable
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h 'hostname; uptime' || echo "$h DOWN"
done

# Patroni healthy (leader + replica streaming, no quorum warnings)
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  'patronictl -c /etc/patroni/patroni.yml list 2>&1 | tail -6'

# OpsCenter serving
curl -m 5 -sk -o /dev/null -w "ops-center: %{http_code}\n" https://ops-center.example.com/health

# Fusebox running on both hosts
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h 'systemctl is-active fusebox'
done
```

Note the project's slug — you will need it throughout. Replace `<slug>` in every command below.

---

## Phase 1 — Pause the project

Set `ProjectIntent.paused = true` so the reconciler stops issuing deploy and health-check actions during the off-boarding window. This prevents a new VM from being started while you are deleting records.

From the OpsCenter remote console on a running VM:

```elixir
alias OpsCenter.Domain.{Project, ProjectIntent}

{:ok, p} = Project.by_slug("<slug>", authorize?: false)
{:ok, intent} = Ash.get(ProjectIntent, [project_id: p.id], authorize?: false)

intent
|> Ash.Changeset.for_update(:update, %{paused: true}, authorize?: false)
|> Ash.update!(authorize?: false)
```

Or from the `/drift` UI: open the project, pause it.

**Done when:** `ProjectIntent.paused == true` and the reconciler shadow run logs show `decision: :paused` for this project.

---

## Phase 2 — Stop running VMs

Stop any VMs on both servers. The VM names follow the pattern `<slug>-<12 hex of artifact hash>`.

```bash
for h in 203.0.113.11 203.0.113.12; do
  echo "=== $h ==="
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    "fusebox-ctl list | grep '^<slug>' | awk '{print \$1}'"
done
```

For each running VM found:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@<host> 'fusebox-ctl stop <vm-name>'
```

**Done when:** `fusebox-ctl list | grep '<slug>'` returns nothing on both hosts.

---

## Phase 3 — Remove from OpsCenter database

Do this in a single transaction. The correct deletion order respects FK constraints; the wrong order produces `ERROR: update or delete on table "projects" violates foreign key constraint`.

### 3.1 Create a temporary index

`reconciler_decisions` has no index on `project_id`. Without one the delete is a sequential scan of the full table (potentially 800 000+ rows) and takes several seconds while holding row locks. Create the index first — it is safe to do concurrently while the app is running.

```sql
CREATE INDEX CONCURRENTLY IF NOT EXISTS tmp_rd_project_id_idx
  ON reconciler_decisions(project_id);
```

### 3.2 Look up the project ID

```sql
SELECT id, name, slug, status FROM projects WHERE slug = '<slug>';
```

Note the UUID — call it `<project_id>` below.

### 3.3 Run the deletion transaction

```sql
BEGIN;
SET LOCAL lock_timeout    = '10s';
SET LOCAL statement_timeout = '60s';

-- Child tables with ON DELETE NO ACTION (must be deleted manually, in this order)
DELETE FROM reconciler_decisions WHERE project_id = '<project_id>';
DELETE FROM replica_states       WHERE project_id = '<project_id>';
DELETE FROM project_intents      WHERE project_id = '<project_id>';
DELETE FROM deployments          WHERE project_id = '<project_id>';
DELETE FROM build_queue          WHERE project_id = '<project_id>';
DELETE FROM build_artifacts      WHERE project_id = '<project_id>';
DELETE FROM vms                  WHERE project_id = '<project_id>';
DELETE FROM releases             WHERE project_id = '<project_id>';
DELETE FROM build_jobs           WHERE project_id = '<project_id>';
DELETE FROM container_bindings   WHERE project_id = '<project_id>';
DELETE FROM alerts               WHERE project_id = '<project_id>';
DELETE FROM alert_notifications  WHERE project_id = '<project_id>';
DELETE FROM health_checks        WHERE project_id = '<project_id>';
DELETE FROM metrics              WHERE project_id = '<project_id>';
DELETE FROM project_memberships  WHERE project_id = '<project_id>';
DELETE FROM vm_boot_tokens       WHERE project_id = '<project_id>';
DELETE FROM swap_attempts        WHERE project_id = '<project_id>';

-- The project row itself (server_network_pools CASCADE; operator_actions NILIFY)
DELETE FROM projects WHERE id = '<project_id>';

COMMIT;
```

### 3.4 Drop the temporary index

```sql
DROP INDEX CONCURRENTLY IF EXISTS tmp_rd_project_id_idx;
```

### 3.5 Verify

```sql
SELECT COUNT(*) FROM projects           WHERE id           = '<project_id>';  -- 0
SELECT COUNT(*) FROM replica_states     WHERE project_id   = '<project_id>';  -- 0
SELECT COUNT(*) FROM reconciler_decisions WHERE project_id = '<project_id>';  -- 0
```

**Done when:** all three return 0.

---

## Phase 4 — Remove HAProxy backends

HAProxy on each host is assembled from per-service snippets in `/etc/haproxy/services.d/`. The snippet for a project on a given server is named `<slug>-<server>.cfg`. Do NOT edit `/etc/haproxy/haproxy.cfg` directly — it is overwritten by Fusebox on every `register_service` call.

Remove the snippet and reassemble via Fusebox's public API on each host:

```bash
# server1
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "fusebox-ctl eval 'Fusebox.HAProxy.deregister_service(\"<slug>-server1\")'"

# server2
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.12 \
  "fusebox-ctl eval 'Fusebox.HAProxy.deregister_service(\"<slug>-server2\")'"
```

Verify:

```bash
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    "grep -i '<slug>' /etc/haproxy/haproxy.cfg && echo FOUND || echo clean"
done
```

Also confirm the snippet files are gone:

```bash
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    "ls /etc/haproxy/services.d/ | grep '<slug>' || echo 'no snippet'"
done
```

**Done when:** both hosts report `clean` and no snippet files.

---

## Phase 5 — Update the vault

The Ansible vault (`infrastructure/group_vars/vault.yml`) is the source of truth for PgBouncer's database list. The `pgbouncer-leader-update` script bakes `DATABASES=(...)` at Ansible deploy time from the vault's `postgresql_databases` list. If the vault is not updated, the entry reappears in `databases.ini` within 30 seconds of the next timer tick.

Edit the vault:

```bash
cd infrastructure
ansible-vault edit group_vars/vault.yml
```

Remove the following entries:

| Section | Entry to remove |
|---|---|
| `postgresql_databases` | The `- name: <slug_db>` + `owner:` block |
| `postgresql_users` | The `- name: <slug>` + `password:` block |
| `vault_postgres_<slug>_password` | Top-level key |
| `vault_<slug>_secret_key_base` | If present |
| `vault_<slug>_release_cookie` | If present |
| Any other `vault_<slug>_*` keys | Clean up all orphaned project secrets |

The DB password is the only tenant secret stored in the vault (it exists there because Ansible needs it during DB creation, before OpsCenter exists — see Playbook 07 §3.3.1). All other tenant secrets live in `OpsCenter.Domain.Secret` rows and will have been deleted in Phase 3 with the `container_bindings` and `secrets` tables.

**Done when:** `ansible-vault view group_vars/vault.yml | grep -i '<slug>'` returns nothing.

---

## Phase 6 — Redeploy PgBouncer

Redeploy the `pgbouncer-leader-update` script from the updated vault so both servers generate a clean `databases.ini` on the next timer tick.

```bash
cd infrastructure
ansible-playbook playbooks/update-pgbouncer-leader-tracking.yml
```

This runs serially (`serial: 1`) — server1 first, then server2. Patroni will restart as part of this playbook. Both Patroni restarts are rolling and safe; check the cluster is healthy after the run:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  'patronictl -c /etc/patroni/patroni.yml list'
```

Expected: one leader + one replica streaming, no lag.

Verify `databases.ini` and the deployed script on both servers:

```bash
for h in 203.0.113.11 203.0.113.12; do
  echo "=== $h ==="
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    "grep '<slug_db>' /etc/pgbouncer/databases.ini && echo FOUND || echo clean
     grep '<slug_db>' /usr/local/bin/pgbouncer-leader-update && echo FOUND || echo clean"
done
```

**Done when:** both hosts show `clean` on both checks.

---

## Phase 7 — Drop PostgreSQL database and user

Only drop the database if you are certain there is no other consumer. If the project's data is needed for archiving, back it up first.

```bash
# Optional backup before drop
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "sudo -u postgres pg_dump -Fc <slug_db> > /tmp/<slug_db>_final_$(date +%Y%m%d).dump"

# Drop (connects to the Patroni leader)
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "sudo -u postgres psql -c 'DROP DATABASE IF EXISTS <slug_db>;'
   sudo -u postgres psql -c 'DROP ROLE IF EXISTS <slug>;'"
```

Patroni replicates the drop to the standby automatically.

**Done when:** `sudo -u postgres psql -c '\l'` no longer lists `<slug_db>`.

---

## Phase 8 — Clean up Ansible group_vars

Remove all project-specific configuration from `infrastructure/group_vars/all.yml`:

- The `projects.<slug>:` block (slug, domain, database, memory, cpu, port, dnat_port, etc.)

Remove DNAT rules from `infrastructure/inventories/production/hosts.yml`:

- The `{ dst: ..., dport: <dnat_port>, to: ... }` lines from both `server1` and `server2` under `firewall_dnat_rules`.

Apply the firewall change:

```bash
cd infrastructure
ansible-playbook playbooks/harden-network.yml --limit servers
```

Verify the rule is gone:

```bash
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    "nft list table inet nat | grep '<dnat_port>' && echo FOUND || echo clean"
done
```

**Done when:** no DNAT rule for this project's port on either host.

---

## Phase 9 — Remove from GitHub

**Deploy key:**

```bash
# List deploy keys for the repo
gh repo deploy-key list --repo <org>/<repo>

# Delete by ID
gh repo deploy-key delete <key-id> --repo <org>/<repo>
```

**Webhook:**

In the GitHub repo settings, delete the webhook pointing to `https://ops-center.example.com/api/webhooks/github` (or deactivate it if you want to keep history).

Stop delivering the key to the build VM: remove the build_agent binding
`DEPLOY_KEY_<SLUG>` (`remove_binding` MCP tool, or `GitHubProvisioner.deprovision/1`,
which does it since B-1206), and delete the `<slug>/deploy_ssh_key` (or
`build_agent/deploy_key_<slug>`) secret. The key file disappears from the build
VM on its next recreate. Don't SSH onto the build VM to delete files: it moves
between hosts, and the old instructions here pointed at decommissioned server1.

If the deploy key was managed by Ansible (`playbooks/add-deploy-key.yml`), remove the key entry from the relevant group_vars and re-run the playbook to prevent it from being recreated on the next site run.

**Done when:** `gh repo deploy-key list --repo <org>/<repo>` shows no key with `build-vm <slug>` in the title.

---

## Verification

All checks must pass.

```bash
# 1. Project gone from OpsCenter
psql -h 127.0.0.1 -p 6432 -U ops_center -d ops_center \
  -c "SELECT COUNT(*) FROM projects WHERE slug = '<slug>';"
# Expected: 0

# 2. No HAProxy backend on either host
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    "grep -i '<slug>' /etc/haproxy/haproxy.cfg && echo FOUND || echo clean"
done
# Expected: clean on both

# 3. No snippet file
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    "ls /etc/haproxy/services.d/ | grep '<slug>' || echo 'no snippet'"
done
# Expected: no snippet on both

# 4. No PgBouncer entry
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    "grep '<slug_db>' /etc/pgbouncer/databases.ini && echo FOUND || echo clean"
done
# Expected: clean on both

# 5. No pgbouncer-leader-update DATABASES entry
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    "grep '<slug_db>' /usr/local/bin/pgbouncer-leader-update && echo FOUND || echo clean"
done
# Expected: clean on both

# 6. No running VMs
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    "fusebox-ctl list | grep '^<slug>' && echo FOUND || echo clean"
done
# Expected: clean on both

# 7. Patroni healthy
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  'patronictl -c /etc/patroni/patroni.yml list'
# Expected: one leader + one replica streaming, no lag

# 8. OpsCenter still serving
curl -m 5 -sk -o /dev/null -w "ops-center: %{http_code}\n" https://ops-center.example.com/health
# Expected: 200
```

**Done when:** all eight pass.

---

## What NOT to do

**Do not edit `/etc/haproxy/haproxy.cfg` directly.** Fusebox assembles it from snippets on every `register_service` call. A direct edit is overwritten the next time any service updates its backend. Use `Fusebox.HAProxy.deregister_service/1` (Phase 4).

**Do not remove the `databases.ini` entry by hand.** The `pgbouncer-leader-update` timer runs every 30 seconds and regenerates the file from the vault's `postgresql_databases` list. Hand-editing the file is reverted within half a minute. Fix the vault first (Phase 5), then redeploy the script (Phase 6).

**Do not delete the OpsCenter `projects` row without clearing child rows first.** The FK constraints on reconciler_decisions, replica_states, project_intents, deployments, and vms are all `ON DELETE NO ACTION`. The delete will fail. See Phase 3 for the correct order.

**Do not skip the temporary index on reconciler_decisions.** Without it, the DELETE performs a sequential scan of the full table while holding row locks. At 800 000+ rows this takes long enough to block the shadow reconciler's inserts and generates lock-wait timeouts. Create the index concurrently before the transaction (Phase 3.1).

**Do not remove bare-metal Server records from OpsCenter without first removing them from Patroni's Raft `partner_addrs`.** This is a separate, more dangerous operation than project off-boarding. Removing a server from the DB while Patroni still counts it as a Raft voter drops the cluster below majority quorum, making PostgreSQL read-only. The 2026-04-20 outage was exactly this. See [`docs/incidents/2026-04-20-a retired host-removal.md`](../incidents/2026-04-20-a retired host-removal.md).

---

## Maintenance: when this file should change

Update this playbook when:
- The FK graph for `projects` changes (new migrations adding child tables).
- Fusebox's HAProxy snippet directory or service ID format changes.
- The vault structure for `postgresql_databases` / `postgresql_users` changes.
- A new off-boarding failure produces a new rule (write the incident first, derive the rule from it).
