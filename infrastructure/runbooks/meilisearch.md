# Meilisearch — Search Engine Runbook

Meilisearch v1.12 provides full-text search for example_app trademark data. Runs as a Podman container
(quadlet) on both servers. **Since the B-094 Phase 2 cutover (2026-06-07), each node builds its own
index from the S3 parquet event log (per-node tail) and HAProxy serves both containers
active/active. There is no rsync and no writer/standby asymmetry for serving reads.**

## Architecture

```
  S3 parquet  data/{bulk,bulletin,api}/...   ── source of truth, append-only ──
                       │
                       │ built ONCE on the ingest VM (example_app_ingest, server4):
                       │   LocalIndexReconciler diffs S3 vs local_index_partitions,
                       │   IndexPartitionWorker fans each batch to EVERY target
                       ▼
        ┌──────────────┴───────────────┐  Meilisearch.index_targets()
        ▼                               ▼  (derived in runtime.exs from serverN)
  server4 Meilisearch container    server5 Meilisearch container
  172.20.4.1:7701               172.20.5.1:7701
        ▲                               ▲
        │ web VMs read node-LOCAL :7701 │ (MEILISEARCH_TAIL_ENABLED=false on web,
        │ no self-build, no re-parse    │  true ONLY on example_app_ingest)
   example_app web VMs (server4)     example_app web VMs (server5)
        └──────────┬────────────────────┘
                   │ HAProxy {fc_bridge_ip}:7700 — meili-local + meili-peer,
                   │ both `check` no `backup` (failover / cross-host reads)
```

- **B-236 fan-out (current):** the index is built **once** on the ingest VM and written to
  **each serving host's** Meilisearch via `Meilisearch.index_targets/0` (the `:meilisearch_servers`
  list, derived in example_app `runtime.exs`: `serverN → 172.20.N.1:7701`).
  `IndexPartitionWorker.apply_ops` writes each ordered batch to every target and marks a
  partition `:indexed` only when ALL targets succeed; a per-target failure → `:failed` →
  reconciler retry (idempotent upsert, so a behind target catches up). Web VMs query
  node-local `:7701` and do **not** self-build (`MEILISEARCH_TAIL_ENABLED=false`; ingest=true).
  This **supersedes** the old per-node self-build (B-094/B-102) and the abandoned ZFS ship
  (B-194/B-195).
- **Fan-out tuning (B-236 follow-up, 2026-06-17):** the meili HTTP client (`Meilisearch.req/1`)
  sets `receive_timeout` = `:meilisearch_receive_timeout_ms` (default **120 s**) + `retry: :transient`,
  and batches are `:meilisearch_index_batch_size` (default **20 000**, was 50k). The 15 s Req
  default + 50k-doc (tens-of-MB) POSTs to a peer over WireGuard were timing out → server5 fell
  ~1.3M docs behind (126 `:failed` partitions). Payload limit is 200 MB (role default), so the
  batch fits; the timeout was the constraint.
- **HAProxy** exposes :7700 on each server's fc-bridge IP. `meili-local` = local container;
  `meili-peer` = the *peer's fc-bridge IP* (routed over wg0), both `check`/no-`backup`.
  - **Gotcha (B-043):** Meilisearch binds the **fc-bridge IP**, not the WireGuard IP. `meili-peer`
    must target the peer's `fc_bridge_ip`; pointing it at `wireguard_ip` leaves the peer DOWN.
- **Divergence detection**: `OpsCenter.Jobs.MeilisearchSyncCheck` (every 15 min) compares both
  containers' doc counts + a faceted digest directly on `:7701` and fires `meilisearch_sync_lag`
  at >5%/>10%. **Raw doc-count is a coarse signal** — it lags during active indexing and the two
  nodes legitimately differ mid-fan-out; the faceted digest (B-209) is the truer measure. Full
  verified per-partition completeness + auto-heal is still owed (B-211/B-212).
- **Snapshots (B-094, partially live)**: the example_app snapshot producer cuts a native
  Meilisearch snapshot into `/var/lib/meilisearch/snapshots/`; fusebox content-addresses it
  and registers an `IndexArtifact` row. This is the backup and the cold-start baseline.

## The :7700 frontend on a BUILD host is a different role (B-969)

Two roles render a `:7700` frontend, and which one you are looking at decides
where to go when it is missing:

| Host class | `:7700` written by | Backend |
|---|---|---|
| `compute` (server4/5) | `roles/meilisearch` → `/etc/haproxy/services.d/meilisearch.cfg`, assembled into the serving HAProxy by `Fusebox.HAProxy.assemble_and_reload/0` | `meili-local` + `meili-peer`, active/active |
| `build_hosts` (server7; server6 runs no Meili since B-3118) | `roles/build_host_proxy` → `/etc/haproxy/haproxy.cfg` (the standalone build-host proxy; there is no serving HAProxy and no `services.d` include) | `meili-local` ONLY |

**A build host must never get a peer.** Its Meili holds its own shard build; a
fan-out to the serving pair would answer a build-host read from a different
dataset. `roles/meilisearch` still skips the peer fact and the serving backend on
`meilisearch_role: build` — that gate is correct and must stay.

**Symptom this closes:** `podman ps` shows `meilisearch … Up N days … 7700/tcp`,
`ss -lnt` shows nothing on 7700, `curl {fc_bridge_ip}:7700/health` → `000`, while
`curl {fc_bridge_ip}:7701/health` → `200`.

`7700/tcp` in `podman ps` is a **red herring**: the quadlet is `Network=host`, so
that column is only the image's `EXPOSE` metadata. There is no port publication
to lose and `-p …` would be wrong here. The container listens on
`MEILI_HTTP_ADDR` (`{fc_bridge_ip}:7701`) and always has. If 7701 answers and
7700 does not, the container is fine and the **frontend** is missing.

Why it matters on a build host at all: example_app's `runtime.exs` sends
**local-first** roles (`web`, indexer) straight at node-local `:7701`, but sends
`parse` / `ingest` roles at the shared `MEILISEARCH_HOST` — which `EnvBuilder`
emits as `http://{fc_bridge_ip}:7700`. Build hosts started carrying `parse`-role
VMs in B-383; until B-969 there was no `:7700` there to carry them, and every
Meilisearch call from those VMs was `ECONNREFUSED`.

```bash
# Diagnose (from the host)
ss -lntp | grep -E ':770[01]'                    # expect BOTH on a build host
curl -s -o /dev/null -w '%{http_code}\n' http://172.20.6.1:7700/health

# Remediate — re-render + seamless reload, no Meili restart, no VM restart
cd infrastructure
ansible-playbook playbooks/site.yml --limit build_hosts --tags build-host-proxy

# Verify from inside a VM (the only place that proves the contract)
ssh -p 22 root@<build-host-public-ip>
ssh -i /var/lib/firecracker/ssh/exec_key root@<vm-fc-bridge-ip> \
  'curl -s -o /dev/null -w "%{http_code}\n" http://172.20.6.1:7700/health'
```

Applying this role **reloads** HAProxy (B-969) rather than restarting it, so the
build VMs' in-flight Postgres sessions through the same proxy survive. It does
not touch the Meilisearch container, so it is safe to run while an index build is
in flight — check first anyway:

```bash
curl -s -H "Authorization: Bearer $MEILI_MASTER_KEY" \
  'http://172.20.6.1:7701/tasks?statuses=enqueued,processing&limit=5' | jq '.total'
```

## Quick Reference

| Task | Command |
|------|---------|
| Check container status | `systemctl status meilisearch.service` |
| Check container logs | `journalctl -u meilisearch.service --since "10 min ago"` |
| Health check (HAProxy) | `curl -s http://172.20.1.1:7700/health` |
| Health check (direct) | `curl -s -H "Authorization: Bearer $MEILI_MASTER_KEY" http://172.20.1.1:7701/health` |
| Document stats (per-server) | `curl -s -H "Authorization: Bearer $MEILI_MASTER_KEY" http://172.20.1.1:7701/indexes/trademarks/stats` — use the **container port 7701**, not the HAProxy frontend 7700: 7700 load-balances/fails over, masking the per-server count you need for a lag diagnosis (server2's container is `172.20.2.1:7701`). |
| Per-node index progress | `psql -d example_app -c "SELECT server_name, status, count(*) FROM local_index_partitions GROUP BY 1,2;"` (expect `indexed` = full partition count on both) |
| Meilisearch task backlog | `curl -s -H "Authorization: Bearer $MEILI_MASTER_KEY" "http://172.20.1.1:7701/tasks?statuses=enqueued&limit=1" \| jq .total` (server2: `172.20.2.1`) |
| Indexing queue state | `psql -d example_app -c "SELECT queue, state, count(*) FROM oban_jobs WHERE queue LIKE 'indexing%' GROUP BY 1,2;"` |
| HAProxy backend state | `echo "show stat" \| nc -U /var/run/haproxy.sock \| grep be_meilisearch` — both `meili-local` and `meili-peer` should be UP |
| Pull latest image | `podman pull getmeili/meilisearch:v1.12` |
| Restart container | `systemctl restart meilisearch.service` |
| Deploy Meilisearch role | `ansible-playbook playbooks/site.yml --tags meilisearch` |

## File Locations

| Path | Purpose |
|------|---------|
| `/etc/containers/systemd/meilisearch.container` | Podman quadlet (systemd unit) |
| `/etc/meilisearch.env` | Environment (chmod 0600, contains master key) |
| `/var/lib/meilisearch/data/` | Persistent data directory (mounted at `/meili_data` in container) |
| `/var/lib/meilisearch/snapshots/` | On-demand snapshot output (B-094; content-addressed by fusebox) |
| `/etc/haproxy/services.d/meilisearch.cfg` | HAProxy backend config |
| `infrastructure/roles/meilisearch/` | Ansible role (tasks, templates, handlers, defaults) |
| `infrastructure/playbooks/site.yml` | Playbook entry (`--tags meilisearch`) |

## Health Checks

### Container status

```bash
# On both servers
systemctl status meilisearch.service
# Should show: active (running)

# Check container is responding
curl -s http://172.20.1.1:7700/health
# → {"status":"available"}
```

### HAProxy backend status

```bash
# Check HAProxy stats (admin socket)
echo "show stat" | nc -U /var/run/haproxy.sock | grep be_meilisearch

# BOTH meili-local and meili-peer should show UP (active/active).
# If meili-peer is DOWN: check the peer's container, then verify the backend
# targets the peer's fc_bridge_ip (172.20.N.1), NOT its WireGuard IP —
# Meilisearch does not listen on the WireGuard IP (B-043).
# If meili-local is DOWN: investigate immediately — that node's container is failing.
```

### Cross-node divergence

```bash
# Compare document counts between nodes — query each CONTAINER directly on
# :7701 (NOT the HAProxy frontend :7700, which load-balances and would hide
# the lag). Both are reachable from either host: fc-bridge subnets are routed
# over wg0. This mirrors exactly what OpsCenter.Jobs.MeilisearchSyncCheck does.
curl -s -H "Authorization: Bearer $MEILI_MASTER_KEY" http://172.20.4.1:7701/indexes/trademarks/stats | jq .numberOfDocuments
curl -s -H "Authorization: Bearer $MEILI_MASTER_KEY" http://172.20.5.1:7701/indexes/trademarks/stats | jq .numberOfDocuments

# A few hundred docs apart with isIndexing:true is normal (fan-out catching up).
# Sustained >5% divergence fires the meilisearch_sync_lag alert. Remember raw
# count is coarse — confirm with the faceted digest / failed-partition count below.

# Per-node partition truth (example_app DB, run on the ingest VM):
psql -d example_app -c "SELECT status, count(*) FROM local_index_partitions GROUP BY 1 ORDER BY 2 DESC;"
```

### Remediation: a node is behind / `:failed` partitions

The index is built on the **ingest VM** (`example_app_ingest`, server4) and fanned to each
host's container. A behind node = `:failed` partitions whose write to that target didn't
complete (historically: the meili POST timing out — see the receive_timeout/batch_size
tuning in Architecture).

```bash
# On the ingest VM (find IP via `fusebox-ctl list | grep example-app-ingest`):
/opt/app/bin/example_app rpc 'ExampleApp.Ingestion.LocalIndexReconciler.reconcile_now()'
# Failed partitions are excluded from `missing` for :local_index_failed_backoff_s
# (default 1800s). To drain them sooner, drop the backoff at runtime then reconcile:
/opt/app/bin/example_app rpc 'Application.put_env(:example_app, :local_index_failed_backoff_s, 300); ExampleApp.Ingestion.LocalIndexReconciler.reconcile_now()'
# DON'T hammer with backoff=0 against a struggling peer — it piles new failures.
# Restore 1800 when drained (or just let the next VM swap reset it to the default).
```

**Deploying a example_app fix to the ingest VM** (it is `version_pinned`, B-193 — a normal
`main` push reaches the WEB project but NOT the pinned ingest):

1. Wait for the web build of your commit to produce a `ready` BuildArtifact (note its `artifact_hash`).
2. Create the reuse symlink on server4 (the B-200 gap — not always auto-created):
   `ln -s ../example_app/<hash>.tar.gz /var/lib/firecracker/artifacts/example_app_ingest/<hash>.tar.gz` (chown -h fusebox).
3. In the ops_center DB: set the **ExampleApp Ingest** `build_artifacts` row `present_on_servers={server4}`,
   and its `project_intents.desired_version`/`desired_source_ref` to the new hash/sha.
4. Poke the reconciler (`OpsCenter.ControlPlane.Reconciler.Loop.reevaluate_all/0`) — it swaps the
   ingest VM (sole writer; brief pause, resumes from HWM).

## Troubleshooting

### Container won't start

```bash
# Check logs for startup errors
journalctl -u meilisearch.service --since "5 min ago" --no-pager

# Common causes:
# 1. Data directory missing or wrong permissions
ls -la /var/lib/meilisearch/data/
# Should be: drwxr-xr-x root root

# 2. Port already in use
ss -tlnp | grep 7701

# 3. Master key missing or invalid
cat /etc/meilisearch.env | grep MEILI_MASTER_KEY
# Must be present and same on both servers

# 4. Image not pulled
podman images | grep meilisearch

# Re-pull and restart
podman pull getmeili/meilisearch:v1.12
systemctl restart meilisearch.service
```

### One node's index diverges (sync-lag alert)

Symptom: `meilisearch_sync_lag` alert, or `numberOfDocuments` differs >5% between nodes.

```bash
# 1. Is the lagging node's tail running? (example_app VM on that node)
#    LocalIndexReconciler logs + per-node Oban queue:
psql -d example_app -c "SELECT queue, state, count(*) FROM oban_jobs WHERE queue LIKE 'indexing%' GROUP BY 1,2;"
# 'available' piling up with nothing 'executing' = the per-node queue is not
# draining: check that the example_app release contains the static per-node
# queue config (ce0116f2) and Oban.Notifiers.PG (the PG-notifier-over-PgBouncer
# trap, see project memory / B-094 §0), and that SERVER_NAME is set in the VM env.

# 2. Poison jobs? available rows stuck at attempt >= max_attempts block the
#    fetch head (B-102 #2). The per-tick discard sweep should clear them;
#    check discarded counts.

# 3. Are partitions failing?
psql -d example_app -c "SELECT server_name, status, count(*) FROM local_index_partitions GROUP BY 1,2;"
# 'failed' rows: check the example_app logs for the S3/indexing error; the
# reconciler retries on the next tick once the cause is fixed.

# 4. Worst case — wipe and rebuild that node's index from S3:
#    delete the node's local_index_partitions rows and let the reconciler
#    re-enqueue everything (hours), or import the latest snapshot and tail
#    from its high-water-mark (minutes, once B-094 snapshot import lands).
```

### Indexing task backlog

Symptom: `meilisearch_task_backlog` alert, or `/tasks?statuses=enqueued`
shows >200 enqueued tasks on either node.

```bash
# Direct container checks; do not query HAProxy :7700 for per-node diagnosis.
curl -s -H "Authorization: Bearer $MEILI_MASTER_KEY" \
  "http://172.20.1.1:7701/tasks?statuses=enqueued&limit=1" | jq .total
curl -s -H "Authorization: Bearer $MEILI_MASTER_KEY" \
  "http://172.20.2.1:7701/tasks?statuses=enqueued&limit=1" | jq .total
```

If the count is rising across consecutive checks:

1. Pause example_app ingestion before host IO saturates:
   `Oban.pause_queue(queue: :ingestion)` inside one example_app VM.
2. Verify live ExampleApp throttle config:
   `MEILI_INDEXING_CHUNK_SIZE`, `MEILI_INDEXING_BACKPRESSURE_LIMIT`, and
   `MEILI_INDEXING_QUEUE_LIMIT`.
3. Check host disk util and Patroni write latency before resuming. The
   2026-06-07 incident showed LMDB mmap writeback can saturate md2 without
   obvious per-process `write_bytes`.
4. Resume only after the task queue drains and `local_index_partitions` parity
   is stable on both nodes.

### One node's container is down

Active/active: the other node serves all search traffic via HAProxy (`meili-peer`).
No data is lost — the index is derived state, rebuilt from S3 by the node's own tail.

```bash
# Restart the container
systemctl restart meilisearch.service

# Verify health, then confirm HAProxy flipped the backend back UP
curl -s http://172.20.N.1:7700/health
echo "show stat" | nc -U /var/run/haproxy.sock | grep be_meilisearch

# The node's tail catches up automatically (LocalIndexReconciler diffs S3 vs
# local_index_partitions; tail_meta covers api).
```

### Memory pressure (host availability, not Meili RSS)

**Meili RSS is NOT an OOM signal (2026-06-23).** Most of it is the mmapped LMDB
index — *reclaimable page-cache* the kernel drops under pressure and that
`MemAvailable` already counts as free. On the dedicated search host (server6) the
index legitimately caches ~36–40 GiB while the host has tens of GiB available.
Two guards + the rewritten alert make this safe:

1. **Meili cgroup ceilings** (`MemoryHigh`/`MemoryMax` in the meilisearch quadlet,
   per-role — frontends 16/22 GiB, build host 42/48 GiB). Past `MemoryHigh` the
   kernel reclaims Meili's *own* evictable cache (throttle, not kill) before the
   host is endangered; `MemoryMax` is a hard backstop so Meili can never OOM the
   host. So Meili RSS now sits *near* `MemoryHigh` by design — do not alarm on it.
2. **zram swap** (8 GiB zstd, `common` role) — absorbs anonymous spikes (an
   indexing burst + a co-tenant build VM peaking together) instead of OOM-killing.
3. **`MeilisearchMemoryHigh` now triggers on host `MemAvailable`** (< 12% warn,
   < 6% critical), the true OOM precursor — evictable cache counts as available,
   so a cache-heavy search host stays quiet; only real *anonymous* exhaustion fires.
   **And only while something is actually stalling on memory:** memory PSI
   (`/proc/pressure/memory`, `some avg60`) must be ≥ 1%. A Firecracker guest's
   touched RAM counts as host "used" for good, so a host with a big VM (server6:
   52 GiB example_app compute) sits under the fraction with PSI 0.00 and is fine.
   An unreadable PSI falls back to the fraction alone.

```bash
# The real signal — available memory (evictable cache counts as available):
free -h                          # look at the "available" column, not "used"
cat /proc/pressure/memory        # some avg60 >= 1 means tasks are waiting on memory
# Meili's cgroup ceiling + current charge (mostly evictable index cache):
systemctl show meilisearch.service -p MemoryHigh -p MemoryMax -p MemoryCurrent
# zram safety valve:
zramctl; swapon --show
# Index on disk (the thing being cached):
du -sh /var/lib/meilisearch/data/

# If host MemAvailable is genuinely low (anon pressure, sustained alert):
# 1. Lower MEILI_MAX_INDEXING_MEMORY (defaults/main.yml; build_hosts.yml for server7) — shrinks indexing-burst anon
# 2. Cap MEILI_MAX_INDEXING_THREADS
# 3. Shed a co-tenant Firecracker VM, or add RAM / a dedicated search host
# Note: lowering these does NOT shrink the steady index mmap — that needs a smaller
# index (sharding B-267, or reviving the B-366 integrity sweep to prune orphans).
```

### Warm-before-ready and cold returns (B-1958, B-2213)

Each activation (every ~4 h per serving host, B-1959) clones a fresh snapshot, so
the host's page cache starts empty. Before the host rejoins the search pool,
`Fusebox.MeiliWarm` prewarms it: a pread pass over the outgoing clone's
residency map, then a replay of production queries until p95 stops improving.
The controller holds the host out of the pool for at most `warm_max_ms`
(15 min), then returns it warm or not, because leaving the site on one host is
worse than a cold host.

Every return logs one line:

```
meili_warm server=server4 state=done read_bytes=… pread_s=83.3 replay=settled passes_p95_ms=[2738→1957→1594] total_s=176.9
```

Normal: `state=done replay=settled`, total 2–5 min. server4 settles higher
(p95 ~1.6–2.3 s vs ~1.3–1.7 s on server5) because it shares page cache with the
builder Meili and build VMs.

**`meili_warm_cold` alert (notify, 6 h TTL):** the host rejoined while its warm
was still `running` (the cap forced it) or after it `failed`. It is serving with
a cold page cache, so expect slow searches until traffic warms it.

```bash
# The return line and the activation phases around it:
#   get_logs project=ops_center filter='_msg:~"meili_warm server=|meili_activation"'
# The helper's own status on the host:
fusebox-ctl rpc 'Fusebox.MeiliWarm.status()'
# Did something compete for IO / page cache during the warm?
free -h; cat /proc/pressure/io
```

A one-off cap on server4 during a heavy build is expected. Repeated caps mean
the hot set no longer fits the host's page cache (capacity, B-1960). A
`failed` warm names the helper's error in `status`.

### Primary key error on index creation

```
ERROR index_primary_key_multiple_candidates_found
```

Documents must not have multiple fields ending in `_id`. The `trademarks` index uses
`primaryKey: "id"` explicitly. If adding new document schemas, ensure `mark_id` or other
`*_id` fields are either renamed or the index is created with `primaryKey` set explicitly.

### Health-check log noise (B-049, resolved)

Meilisearch INFO-level access logs for `GET /health` were previously misclassified as errors.
Fixed by:
- HAProxy health check interval: 5s → 30s (6× noise reduction)
- `repeated_identical_errors` rule excludes `meilisearch GET /health` entries

If this recurs, check:
```bash
# Verify HAProxy health check interval is 30s
grep "inter" /etc/haproxy/services.d/meilisearch.cfg
# Should show: default-server inter 30s

# Verify log level is warn (not info)
grep MEILI_LOG_LEVEL /etc/meilisearch.env
```

### Index recreation (per node)

If a node's index needs to be recreated (schema change, corruption), do it on THAT node's
container (`:7701` direct); the other node keeps serving meanwhile.

```bash
# 1. Delete the index on the affected node (example: server1)
curl -X DELETE \
  -H "Authorization: Bearer $MEILI_MASTER_KEY" \
  http://172.20.1.1:7701/indexes/trademarks

# 2. Recreate with explicit primary key
curl -X POST \
  -H "Authorization: Bearer $MEILI_MASTER_KEY" \
  -H "Content-Type: application/json" \
  http://172.20.1.1:7701/indexes \
  -d '{"uid": "trademarks", "primaryKey": "id"}'

# 3. Re-apply settings (from docs/infrastructure.md §Index: trademarks)
curl -X PATCH \
  -H "Authorization: Bearer $MEILI_MASTER_KEY" \
  -H "Content-Type: application/json" \
  http://172.20.1.1:7701/indexes/trademarks/settings \
  -d '{
    "searchableAttributes": ["text_raw", "text_norm"],
    "filterableAttributes": ["jurisdiction", "source", "status", "mark_type", "nice_classes", "vienna_classes", "is_negative", "application_date"],
    "sortableAttributes": ["fetched_at"]
  }'

# 4. Trigger that node's per-node rebuild in example_app's DB:
#    DELETE FROM local_index_partitions WHERE server_name = 'server1';
#    LocalIndexReconciler re-enqueues every partition for this node on its next tick.
#    (Once B-094 snapshot import lands, prefer import-snapshot-then-tail.)
```

## Configuration Reference

| Variable | Default | Location | Description |
|----------|---------|----------|-------------|
| `MEILI_ENV` | `production` | `/etc/meilisearch.env` | Runtime environment |
| `MEILI_MASTER_KEY` | (vault) | `/etc/meilisearch.env` | Admin API key (same both servers) |
| `MEILI_DB_PATH` | `/meili_data` | `/etc/meilisearch.env` | Database path inside container |
| `MEILI_NO_ANALYTICS` | `true` | `/etc/meilisearch.env` | Disable telemetry |
| `MEILI_MAX_INDEXING_MEMORY` | `4GiB` (serving hosts), `16GiB` (server7 builder) | `/etc/meilisearch.env` + `defaults/main.yml` | Indexing-task memory cap. Harmonised to the role default on both serving hosts 2026-06-21 (server5's old 8GiB override removed). **CONTRADICTED 2026-07-29 (B-783):** this previously read "inert on serving hosts (server4/5) since the B-267 sharded cutover — only server6 indexes". That is not what the fleet does: server4, server5 AND server7 were all observed running `documentAdditionOrUpdate` tasks against `trademarks_large`/`uspto`/`dkpto`, completing ~50k-doc batches in 140-240 s. Either the doc was stale or the architecture changed back — **unresolved**, and it matters because it changes what the correct recovery for a wedged serving host is. |
| `MEILI_HTTP_PAYLOAD_SIZE_LIMIT` | `200MB` | `/etc/meilisearch.env` + `defaults/main.yml` | Max request body size |
| `MEILI_LOG_LEVEL` | `warn` | `/etc/meilisearch.env` + `defaults/main.yml` | Log verbosity |
| `MEILI_HTTP_ADDR` | `{fc_bridge_ip}:7701` | `/etc/meilisearch.env` | Listen address (fc-bridge, NOT WireGuard) |
| `meilisearch_version` | `v1.12` | `defaults/main.yml` | Container image tag |
| `meilisearch_data_dir` | `/var/lib/meilisearch/data` | `defaults/main.yml` | Host data volume path |
| `meilisearch_snapshot_dir` | `/var/lib/meilisearch/snapshots` | `defaults/main.yml` | Snapshot output dir (B-094) |
| `meilisearch_container_port` | `7701` | `roles/meilisearch/defaults/main.yml`, mirrored in `roles/build_host_proxy/defaults/main.yml` (B-969) | Container listen port. The mirror is deliberate: the build-host frontend must not gain a dependency on the serving role, and server6/7 are slated for retirement. If the pair ever changes, change BOTH. |
| `meilisearch_haproxy_port` | `7700` | same pair | HAProxy frontend port, on BOTH the serving (`roles/meilisearch`) and build-host (`roles/build_host_proxy`) frontends. |
| `meilisearch_per_node_index` | `true` | `defaults/main.yml` | B-094 Phase 2 state: no rsync, active/active. **Do not flip back to false** — that recreates the rsync cron and re-demotes the peer to `backup`. |

## Ansible Deployment

```bash
# Deploy Meilisearch role on both servers
cd infrastructure
ansible-playbook -i inventories/production/hosts.yml playbooks/site.yml --tags meilisearch

# This will:
# 1. Create /var/lib/meilisearch/data/ and /var/lib/meilisearch/snapshots/ if missing
# 2. Pull getmeili/meilisearch:v1.12 container image
# 3. Deploy quadlet to /etc/containers/systemd/meilisearch.container
# 4. Deploy env to /etc/meilisearch.env (0600, with vault master key)
# 5. Start and enable meilisearch.service
# 6. Deploy HAProxy backend to /etc/haproxy/services.d/meilisearch.cfg
#    (active/active; peer targeted at the peer's fc_bridge_ip over wg0)
# 7. Ensure the legacy rsync cron is ABSENT (B-094 Phase 2)
# 8. Trigger HAProxy reassemble + reload
```

## Dependencies

- **Podman** (quadlet/systemd container runtime)
- **WireGuard** (routes the fc-bridge subnets between hosts; carries the HAProxy peer backend)
- **nftables** (ports 7700/7701 open from fc-bridge, WireGuard, and localhost)
- **HAProxy** (services.d config assembled by `Fusebox.HAProxy.assemble_and_reload/0`)
- **example_app** (consumer + indexer — `LocalIndexReconciler`/`LocalIndexPartitionWorker` per-node
  reindex, `MeilisearchTail.Poller` api tail, S3→Parquet→Meilisearch ingestion)
- **S3 parquet log** (source of truth — the index is derived state, rebuildable per node)

## Indexing stalled vs. merely busy (B-783)

**A deep task queue does not mean anything is wrong.** On 2026-07-29 the
`meilisearch_task_backlog` alert fired on server4, server5 and server7 within
25 minutes. It looked like one fleet-wide event. It was two different things:

| host | enqueued | completing? | verdict |
|---|---|---|---|
| server4 | 237 | +166 tasks / 120 s | organic ingest, draining |
| server7 | 222 | +54 tasks / 120 s | organic ingest, draining |
| server5 | 263 | **+0** | **deadlocked ~55 min** |

Queue depth was equally true of all three. The property that separates them is
whether work is **finishing**.

### Tell them apart

```bash
# Meilisearch listens on the FC-BRIDGE address, port 7701.
# 127.0.0.1:7700 is HAProxy in front of it — querying that will mislead you.
set -a; . /etc/meilisearch.env; set +a
A="Authorization: Bearer $MEILI_MASTER_KEY"; U="http://$MEILI_HTTP_ADDR"

for st in enqueued processing succeeded; do
  printf "%s=%s " "$st" "$(curl -s -H "$A" "$U/tasks?statuses=$st&limit=0" \
    | grep -oE '"total":[0-9]+' | cut -d: -f2)"
done; echo
```

Run it **twice, ~2 minutes apart**. If `succeeded` advances, the host is busy —
leave it alone. If `succeeded` is unchanged while `processing > 0`, it is stuck.

Cross-check against a peer: a normal batch of ~50k documents completes in
**140–240 s**. A batch `processing` for more than ~15 minutes is not slow, it is
wedged.

```bash
# how long has the in-flight batch been running?
curl -s -H "$A" "$U/tasks?statuses=processing&limit=1" \
  | grep -oE '"startedAt":"[^"]*"'
```

### A third verdict: draining, but far too slowly to matter (B-1183)

The advancing/not-advancing test above is binary, and on 2026-08-21 that let
server7 read as healthy while it was three days from catching up. `succeeded`
**was** advancing — by exactly **one task per two minutes**, against a queue of
**1,873**. By the rule as written ("if `succeeded` advances, the host is busy —
leave it alone") the correct call would have been to walk away.

So compare the rate to the depth, not just to zero:

```bash
# tasks completed per minute vs. how many are waiting
before=$(curl -s -H "$A" "$U/tasks?statuses=succeeded&limit=0" | grep -oE '"total":[0-9]+' | cut -d: -f2)
sleep 120
after=$(curl -s -H "$A" "$U/tasks?statuses=succeeded&limit=0" | grep -oE '"total":[0-9]+' | cut -d: -f2)
depth=$(curl -s -H "$A" "$U/tasks?statuses=enqueued&limit=0" | grep -oE '"total":[0-9]+' | cut -d: -f2)
rate=$(( (after - before) * 30 ))   # per hour
echo "completing ${rate}/h against ${depth} queued"
```

If the drain time runs to days, treat it as an incident even though nothing is
technically stuck. Healthy here is thousands of documents per second, not one
852-document task per six minutes.

**The cause was almost always memory, and Meili is the victim rather than the
culprit.** Check whether the indexer has been swapped out — this is the single
most useful command for a slow (as opposed to wedged) indexer:

```bash
awk '/^VmSwap/{print $2" kB swapped"}' /proc/$(pgrep -x meilisearch)/status
swapon --show
```

On server7 that read **15.8 GiB** — the whole zram device, and Meilisearch was
essentially its only occupant. What gets swapped is the *anonymous* indexing
buffer, i.e. exactly `MEILI_MAX_INDEXING_MEMORY`, so the indexer ends up doing
its merges against compressed memory. The RSS looks modest and misleading
(7.4 GiB) precisely because the expensive part is no longer resident.

Relief, in the order that costs least:

```bash
# 1. ARC is evictable but will NOT reliably shrink in time — it sat at 23.2 GiB
#    of a 24 GiB cap while the kernel compressed Meili instead. Runtime, instant,
#    reversible. Persist via host_vars + roles/zfs, do not leave it hand-set.
echo $((8*1024*1024*1024)) > /sys/module/zfs/parameters/zfs_arc_max

# 2. Shrink the indexing budget to something that FITS, then restart. A budget
#    that fits beats a bigger budget that swaps.
sed -i 's/^MEILI_MAX_INDEXING_MEMORY=.*/MEILI_MAX_INDEXING_MEMORY=6GiB/' /etc/meilisearch.env
systemctl restart meilisearch     # frees the swapped pages outright
```

**Size a Meili host from CONFIGURED guest memory, never from Firecracker RSS.**
Firecracker RSS grows lazily as the guest touches pages, so a VM measured soon
after it starts looks far smaller than it will become. server7's memory budget
was written against `~24 G` of example_app VMs when the real allocation was
**64 GiB** (build 48 + parse 16), and the gap only bit three weeks later when a
redeploy let the build VM grow into all of it. Note also that the sizes that
bind live in the `placements` table, not `Project.composition` — the two can
disagree indefinitely (B-696).

### Recovering a wedged instance — two traps

**1. `systemctl restart` does NOT clear it.** The scheduler comes back,
re-acquires the same batch, and wedges again with byte-identical counters. The
service reports `health: available` throughout, so "it's green" is not evidence
of recovery.

**2. A task cancellation posted while wedged just queues behind the wedge.**

```
POST /tasks/cancel?uids=...
-> {"taskUid":491360,"type":"taskCancelation","status":"enqueued"}   # never runs
```

That also rules out a poison-document theory: a batch Meilisearch cannot cancel
is a scheduler fault, not a data fault.

**What works — `stop` then `start`, not `restart`:**

```bash
# 1. queue the cancellation for the stuck batch (it will not run yet)
UIDS=$(curl -s -H "$A" "$U/tasks?statuses=processing&limit=50" \
  | grep -oE '"uid":[0-9]+' | cut -d: -f2 | paste -sd,)
curl -s -X POST -H "$A" "$U/tasks/cancel?uids=$UIDS"

# 2. full stop/start — on a fresh scheduler the queued cancellation runs
#    BEFORE the batch is re-acquired, which is what breaks the loop
systemctl stop meilisearch.service && sleep 8 && systemctl start meilisearch.service
```

**Verify by watching `succeeded` ADVANCE**, not by `health`. Confirmed recovery
on 2026-07-29 looked like: `canceled=15`, `processing=6`, ~25% CPU, then +193
completions in 70 s and the queue falling.

### Confirming it is not disk or memory

Both were ruled out on the wedged host and are worth ruling out before assuming
a scheduler fault:

```bash
PID=$(pgrep -x meilisearch | head -1)   # NOT the `tini`/`sh` wrapper —
                                        # `grep /bin/meilisearch` matches both
read _ _ _ _ _ _ _ _ _ _ _ _ _ u1 s1 _ < /proc/$PID/stat; sleep 10
read _ _ _ _ _ _ _ _ _ _ _ _ _ u2 s2 _ < /proc/$PID/stat
echo "cpu jiffies over 10s: $((u2-u1+s2-s1))"     # wedged: ~4 (idle)
for t in $(ls /proc/$PID/task); do cat /proc/$PID/task/$t/wchan; echo; done \
  | sort | uniq -c | sort -rn | head -3            # wedged: 24x futex_do_wait
```

Note `ps -eo pcpu` reports a **lifetime average**, not an instantaneous rate — it
read 54% on a process that was doing nothing, and reading it as current CPU is
how the stall got misdiagnosed as "working on a large batch".


## Retiring Meilisearch on a host (B-3118)

Done for server6 on 2026-12-08, after every shard served Gold and its
migration-era reference copy had no reader left.

1. Confirm nothing reads it: the app config (`MEILISEARCH_*_SERVER` keys in the
   project's config) and `ss -tnp | grep 7701` on the host for live clients.
2. Set `meilisearch_enabled: false` in the host's `host_vars` and remove its
   `rpool/meili` entry from `zfs_datasets`. Add the host to
   `@meili_retired_hosts` in `lib/ops_center/release.ex` so ops_center stops
   declaring `meilisearch.service` there; `managed_service_topology_test.exs`
   fails until the two agree.
3. Run the role on that host only:
   `ansible-playbook playbooks/site.yml -t meilisearch --limit <host>`.
   The retire path stops the unit, removes the quadlet, `/etc/meilisearch.env`
   and drop-ins, reloads systemd and removes the image. It never touches data.
4. Destroy the dataset deliberately, after checking it is unmounted and has no
   clones: `zfs list -H -o name,origin | grep meili`, then
   `zfs destroy -r rpool/meili`.
5. Verify: `systemctl status meilisearch` reports the unit not found, and no
   `meilisearch.service` alert fires for the host after the next ops_center deploy.
