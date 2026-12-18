# Meilisearch sharded build→serve auto-sync (B-279 / B-280 / B-297)

How to enable + operate the **automatic** build→serve cadence: server7 builds the
per-tenant shards, the controller ships only the delta when the index advances, and
promotes it live on server4/5 with **zero search downtime** (rolling restart-import).

> **Status (2026-06-20):** controllers built + tested, ship **dark**. This is the
> enablement procedure for the watched go-live. Fully reversible (it's two env vars).
> Background: `docs/meili-sharded-cutover-2026-06-19.md` (the manual cutover this
> automates) + B-279/B-280/B-297 tickets.

## Topology

| | Build (server7) | Serve (server4 + server5) |
|---|---|---|
| role | `example_app_build`, sole sharded indexer | `example_app` web, federated search |
| meili dataset | `rpool/meili` (built shards) | recv base `<pool>/meili_recvbase`; served `<pool>/meili` (a `zfs clone` of `recvbase@<latest>`) at `/var/lib/meilisearch` |
| pools | `rpool` | server4 `rpool`, server5 `hot` |

`serving_targets` (baked in `config/runtime.exs`, prod-only):
`server4` and `server5` both base `rpool/meili_recvbase` live `rpool/meili`
(server5 was on `hot` 2026-11-13 to 2026-12-08, B-2685); mountpoint `/var/lib/meilisearch`. Live is a
**sibling** of base (never a child — a child clone makes `zfs receive` into the base
fail "busy", froze the replica 2026-06-15).

## How it works once enabled (`MeiliReplicationTick`, every 2 min)

1. **Transport** (`transport_once`, B-279 + B-297 gate): reads the build + serving
   Meili **task-uid** watermarks (cheap `/tasks` read, no quiesce). Only when the
   build is **ahead of every serving host AND idle** (`pending == 0`) does it
   quiesce → snapshot `rpool/meili@meili-<hwm>` → `zfs send -i` the delta to each
   `*_recvbase` → base-aware GC. Idle/unknown ticks do nothing (no quiesce).
   **Busy defers but never starves (B-454):** once the oldest confirmed recv-base
   exceeds the staleness budget (default **2h**, `MEILI_TRANSPORT_MAX_STALENESS_MIN`),
   a busy builder is quiesced anyway — the quiesce pauses EVERY writer
   (`LocalIndexReconciler` + the api-tail Poller, example_app B-454), so the drain
   is a finite backlog. A failed forced cycle backs off 30 min
   (`transport_force_cooldown_ms`) so a drain that can't converge yet (e.g. a
   mid-flight settings reindex) isn't pause/resume-thrashed every tick. Watch for
   `forcing a ship despite a busy builder` in the tick log — occasional is by
   design; EVERY window means the builder never goes idle (tune the budget or
   investigate load).
2. **Activation** (`activate_once`, B-280): one host at a time —
   `gate_out` (HAProxy `be_meilisearch` maint) → `meili_activate` (stop meili →
   `zfs destroy` the live clone → clone `recvbase@<hwm>` → start) → `verify` (local
   `/health`) → `return` to pool. Structurally never both serving hosts out, so the
   peer always serves → **no search blip**. Idempotent; resumes mid-roll after a crash.

   **Warm before ready (B-1958):** a new clone starts with an empty page cache.
   `meili_activate` records the outgoing clone's resident pages (`sudo
   /usr/local/sbin/meili-warm map` → `/var/lib/meili-warm/residency.json`) just
   before stopping Meili, then starts a transient `meili-prewarm` unit that reads
   the same ranges of the new clone. Then, still out of the pool, the unit replays
   production-shaped federated searches against the new Meili. Each pass is 120
   queries drawn fresh from `/var/lib/meili-warm/queries.json`, a pool of real
   mark names that `map` refreshes from the outgoing Meili. The replay covers only
   the indexes example_app actually searches. example_app's builder publishes that set
   into Meili as `meta_serving_set/live`, so it ships with the snapshot. Without
   it, the replay falls back to every `trademarks_*`/`marks_gold_*` index; the
   status shows `replay.index_set`. Passes continue until
   p95 is under 750 ms or improves by less than 20%, capped at 10 min and 8 passes.
   Why both steps: the page pre-load alone left p99 at 6.3 s against 0.56 s warm
   (server4, 2026-10-12). `verify` keeps the host out of the pool while that unit
   runs, at most `warm_max_ms` (15 min); then it returns warm or not. Each return
   logs `meili_warm server=… state=… replay=settled passes_p95_ms=[…]`.
   Everything is fail-open: no helper, a failed map, or a failed start just means
   an unwarmed return, as before B-1958. Inspect: `systemctl status meili-prewarm`,
   `cat /var/lib/meili-warm/status.json` (read_bytes, secs, MB/s, `replay.passes`), or
   `Fusebox.ControlPlane.meili_warm_status()`. Disable per call with
   `warm: false` in the adopt opts. The helper + sudoers come from the `fusebox`
   role (`--tags meili_warm,sudoers`).

   **Cadence (B-1959):** a host rolls only once the set it serves is more than
   `activation_lag_threshold_ms` (**4 h**) behind what it has received, by hwm
   difference or by wall-clock age. Ships still land every ~35 min into the recv
   base; only the clone + restart is batched. Each activation is a cold start (a
   new clone has an empty page cache), so rolling less often is the point: about
   6 rolls per host per day instead of ~40. The wall-clock half means a receive
   refused for space (B-767) cannot freeze a host below the threshold: it rolls
   onto what landed, which releases the old base, and the next ship fits.
   Override without a code change: `MEILI_ACTIVATION_LAG_MIN` on ops_center
   (e.g. `10` restores the old cadence), then restart ops_center.

## Preconditions

- [ ] ops_center deployed with this config (`serving_targets` populated; B-297 gate +
      B-280 controllers present). `/drift` shows the `MEILI ACTIVATION //` panel with
      both hosts and a target hwm (observe-only RPCs prove reachability).
- [ ] `<pool>/meili_recvbase` exists on **both** server4 + server5 with the common
      base snapshot (the cutover left `@cutover`/`@catchup*`). Verify:
      `zfs list -t snapshot rpool/meili_recvbase` (s4 and s5).
- [ ] server7 build host healthy + indexing (the sole builder); replication key path
      works (server7 → serving `zfs recv`, B-279 firewall fix `58d50cd`).
- [ ] `example_app` build/serve on the **same** version (B-282 lockstep) — the doc
      schema the builder writes must match what web serves.

## Enable (the cutover)

Both flags are env vars on the ops_center VM (`Project.config`), default off — no
redeploy, instantly reversible. **Enable both together** (the B-297 gate compares
build vs serving; transport alone re-quiesces until activation catches serving up).

1. **Dry-run one cycle first (dark).** rpc into ops_center and run a single
   transport + activation with the live RPC path to validate on the real pools
   before continuous operation:
   ```
   OpsCenter.ControlPlane.MeiliReplication.transport_once()   # → {:ok, :no_change|:ship|...}
   OpsCenter.ControlPlane.MeiliReplication.activate_once()    # → one primitive, observe
   ```
   (These return `{:ok, :disabled}` while the flags are off — to dry-run, temporarily
   set the env, or call with the flags on for one tick and watch `/drift`.)
2. **Set both env vars** on the ops_center VM and let the reconciler restart it (or
   restart the app): `MEILI_TRANSPORT_ENABLED=true`, `MEILI_ACTIVATION_ENABLED=true`.
3. **Watch one full cycle** on `/drift` + logs (`MeiliReplicationTick[transport]` /
   `[activate]`): transport ships a delta only when the build advanced; activation
   rolls server4 then server5. Run `curl https://app.example.com/health` in a loop
   across the activation — it must stay 200 (zero blip).
4. **Confirm convergence:** build + both serving Meili task-uids equal → next ticks
   log `:no_change` (no quiesce). `/drift` activation panel shows `:converged`.

## Verify it's actually gating (not thrashing)

- An **idle** tick (no new index work) must do **zero** quiesce — confirm no
  `meili_quiesce_build` in the logs when caught up. The whole point of B-297.
- A real index advance (e.g. a fresh USPTO/CN bulletin lands + indexes) triggers
  exactly one transport + one rolling activation, then settles.

## Rollback / disable

- **Instant:** unset `MEILI_TRANSPORT_ENABLED` / `MEILI_ACTIVATION_ENABLED` (restart
  ops_center). Cadence stops; serving stays on the last activated clone. No data risk.
- **If an activation half-rolled** (one host out of pool): the controller is
  idempotent — re-enabling resumes the roll. To manually return a gated-out host,
  the pool ops are **fleet-wide with per-host relative labels** (B-303): the
  `be_meilisearch` backend names a host's own meili `meili-local` and the peer's
  `meili-peer`. So returning `server4` means `meili_pool_in("meili-local", [])` on
  server4's fusebox **and** `meili_pool_in("meili-peer", [])` on server5's. Easiest:
  just re-enable activation and let the controller's `{:return, …}` step do it.
- **Fallback transport** (manual catch-up, the cutover method): see
  `docs/meili-sharded-cutover-2026-06-19.md` (snapshot → `zfs send -i` push →
  coordinated clone-activate).

## Alert: `meili_activation_lag` (B-833) — received but not promoted

Fires per **serving** host when the snapshot it has RECEIVED is much newer than
the one it is SERVING (`received_hwm` − `adopted_hwm`). Thresholds are bands
above the controller's `activation_lag_threshold_ms` (B-1959): warn at threshold
+ one ship interval (min 20 min) = **4 h 35 min** at the 4 h default, critical at
threshold + `transport_max_staleness_ms` (the 2 h force-ship budget) = **6 h**.

**This is the promote side, not the ship side.** Bytes landed; activation is not
picking them up. Distinguish from its neighbours:

| Alert | Question | Scale |
|---|---|---|
| `meili_activation_lag` | received something newer than I serve? | threshold + 35 min / + 2 h |
| `meili_ship_lag` | have I received what the builder BUILT? | 2 h / 6 h |
| `meili_serving_stale` | is what I serve OLD? | 8 h / 24 h |
| `meili_ship_failing` | did this host's `zfs send` fail? | per cycle |

Triage:

1. `journalctl -u ops-center` (or VictoriaLogs `service:ops_center`) for
   `meili_activation phase=… server=<host> lag_ms=… threshold_ms=…`.
   - Repeated `gate_out` at a high, non-falling `lag_ms` → the roll keeps
     starting and never catches up. Usually the ZFS receive is slower than the
     build cadence; check `MeiliReplicationTick[transport]` for sustained `:busy`.
   - `{:wait, {:awaiting_transport, _}}` on `[activate]` → still receiving; not
     an activation fault. Let it finish.
2. Confirm the recv base actually holds the newer snapshot:
   `ssh -p 22 root@<host> "zfs list -t snapshot rpool/meili_recvbase | tail -5"`.
   Cross-check against `host_facts` → `meili_recv.newest_hwm` (added in B-833;
   `meili.newest_hwm` describes the live clone and is legitimately empty on a
   serving host).
3. Check the host is not stuck OUT of the HAProxy search pool — a host held out
   cannot complete `return` and will sit at a fixed lag. `/drift` shows pool
   state; B-549 covers the both-hosts-out deadlock.

**Do not** reach for `meilisearch_task_backlog` to judge replication health on a
serving host. That queue is the **builder's**, carried in verbatim by the ZFS
clone (Meili keeps its task DB inside the data directory), and since B-833 the
rule only evaluates `MeiliReplication.build_server/0` for exactly that reason.

## Alert: `meili_ship_lag` (B-860) — the receiver never got it

Fires per **serving** host when its `meili_recv_newest_hwm` trails the build
host's `meili.newest_hwm` by more than `transport_max_staleness_ms` (warn 2 h,
critical 6 h). Both halves come from `host_facts` (~60 s fresh), so it keeps
working when the transport itself is the broken thing.

This is the **ship side measured as an outcome**, which is why it exists
alongside `meili_ship_failing`: that rule needs a cycle to be actively reporting
an error, so a persistent freeze shows up as intermittent alerts (observed
2026-07-31: raised 07:41, "resolved" 08:03 with the host still frozen, silent
until the next cycle produced a fresh error). `meili_ship_lag` describes the
condition, not the event.

### The deadlock signature — read this before destroying anything

On 2026-07-31 half of example_app's search traffic served a 5.3-hour-old corpus.
The chain, and why it does **not** self-recover:

1. The receiver lacks free space → fusebox refuses the send with
   `:insufficient_recv_headroom` (the B-767 guard, deliberately protecting a host
   that also runs PostgreSQL — **this guard is correct, do not relax it**).
2. The receiver stays pinned on its old base.
3. The builder therefore **cannot prune that base**, so its `usedbysnapshots`
   climbs and `host_storage_pressure` fires *on the builder*.
4. The builder cuts a new snapshot every ~32 min, so `needed_bytes` **grows every
   cycle** (115.3 GiB at 07:41 → 125.3 GiB by 08:34). Each cycle makes the next
   one harder.

So **snapshot bloat on the build box is usually a symptom of a stuck receiver.**
Destroying bases there to reclaim space breaks the incremental chain and forces a
full reseed — the opposite of the fix.

### Recovery

1. Identify the lagging host from the alert (or `index_state` / `host_facts`).
2. Find reclaimable space **on that receiver** — start with
   `/var/lib/firecracker/artifacts/`. In the 2026-07-31 case it was 134 GB of
   orphaned B-094 `.snapshot` files whose producer had been dead for 27 days
   (`IndexSnapshotGc` gained an age bound + orphan sweep in B-860 so that
   specific class drains itself now).
3. Free the space, then **wait for the next transport cycle** (~32 min). The
   refusal is re-evaluated per cycle; it does not retry immediately.
4. The builder prunes itself once the receiver catches up — no manual `zfs
   destroy` (verified: 165 → 64 GiB, pool 69% → 32%, unattended).

ZFS trap seen twice during that recovery: after a large `rm` or `zfs destroy`,
`zfs list` / `zpool list` capacity **lags**. Check `zpool get freeing <pool>` and
re-read once it drains — do not conclude the delete failed because `avail` did
not move.

## Notes / gotchas

- Watermark = Meili **task uid** (not doc-count — updates don't change counts; not
  `MeiliQuiesce.hwm()` which is wall-clock). Build vs serving uids are comparable —
  the served set is a clone of the build's `data.ms` (same LMDB task lineage).
- `meili_activate` **destroys + re-clones** the live dataset each cycle (`rpool/meili`
  / `hot/meili`). That's expected; the host is out of the HAProxy pool during it.
- Base-leak watch: `/drift` `MEILI BASE SNAPSHOTS //` — snapshot count should stay
  bounded (confirmed bases + rollback budget). A climbing count = GC problem (B-205).
- **Per-host send-failure watch (B-453): the `meili_ship_failing` alert** fires
  when a serving host's `zfs send` in the transport cycle fails while the other
  host ships fine — the silent per-host divergence that froze server4 at a
  4-day-old snapshot with zero signal (2026-07-02). It reads the build box's last
  transport-cycle result (`meili_transport_status` on server7's fusebox) and fires
  within minutes (the engine's consecutive-failure debounce over the `*/2` cycle),
  well before the 8h `meili_serving_stale` proxy. **Diagnose:** read the exact send
  error from `meili_transport_status` (`result.targets` → `{server, {:error, …}}`)
  and the `MeiliReplicationTick[transport]` logs. **The common broken-chain case:**
  the host's `from` base was GC'd off the build box (the B-453 GC-hole is now closed
  for *read-failure* drops, but a genuinely-absent base still breaks the `-i`
  chain), so every `send -i` fails on the send side forever — recover by reseeding
  that host: `Fusebox.ControlPlane.reset_meili_replica/1` on the build box, then let
  the next cycle do a full send. (Auto-reseed is not yet wired — B-453 residual.)
- **Receive-side headroom gate (B-767).** Before streaming an increment, the
  build box asks the RECEIVER (over BEAM RPC — the replication SSH key is pinned
  to a `zfs recv`-only forced command and cannot answer questions) whether it can
  absorb the exact `zfs send -nP` stream size and still keep
  `meili_recv_floor_bytes` (20 GiB) of post-reservation pool `available`. If not,
  the receiver escalates reclamation cheapest-first — recv rollback slack
  (`keep: 1`), then `gc_goldens(keep_recent: 1)`, then `0` — and if it still
  cannot fit, **that target's send is REFUSED** (`{:insufficient_recv_headroom,
  …}`, telemetry `[:fusebox, :zfs, :meili_recv_refused]`). The host's served
  corpus then stays at its last good snapshot, which is strictly better than the
  alternative: on 2026-07-28 an unguarded ~40 GiB `recv` onto ~25 GiB of headroom
  filled server4's rpool, PANICked the colocated PostgreSQL on a WAL write, and
  killed Patroni's raft thread — costing 3 h of HA (see
  [patroni-member-unhealthy.md](patroni-member-unhealthy.md) cause 1b). A refusal
  surfaces as `meili_ship_failing` for that host, same as any other send failure.
  Fail-open by design: no `peer_node`, an unreachable peer, or an unqueryable pool
  all proceed as before. Note this gate makes the *sender* refuse; B-622's floor
  guards the sender's own pool and is unchanged.
- **Starvation watch (B-454): the `meili_serving_stale` alert** fires when a
  serving host's *activated* snapshot is > 8h old (critical > 24h) while the
  builder is ahead — i.e. the force-ship itself is failing. Diagnose from the
  `MeiliReplicationTick` logs: steady `[transport]: :busy` past the budget =
  the force path is being held (check `{:busy, :force_cooldown}` — a failing
  cycle; read `meili_transport_status` on server7's fusebox for the last error);
  `[activate]: {:wait, {:awaiting_transport, s}}` = bytes shipped, activation
  stuck on that host. `IndexReplicaState` (`index_state` MCP / `/drift`) carries
  each serving host's `received_hwm`/`adopted_hwm` plus the builder row.
- **Inverted-uid starvation (B-460):** steady `[transport]: :no_change` while
  the builder's doc count is ahead of serving. The serving hosts' local
  api-tail writes bump their task uids past the builder's, so the uid gate
  reads "caught up" forever (live 2026-07-05: build uid 255_772 vs serving
  261_902/259_623, builder 3.9M docs ahead). Since B-460 the staleness budget
  overrides `:no_change` too, so this self-heals within one budget window; if
  it persists, the forced cycles are dying — usually `{:quiesce_timeout,
  :builds_in_flight}` (B-456: an in-flight chunk build outlives the 10-min
  drain; one was observed holding `in_flight=1` for 35+ min). Manual recipe:
  on the build VM pause `LocalIndexReconciler` during an `in_flight() == 0`
  window, then `transport_start` immediately — and RESUME the reconciler +
  tail poller afterwards whatever happens (the tail's `set_paused` call can
  need ~15 min of retries while it is mid-apply).
- Recv-side snapshot hygiene: the build-box GC does **not** prune the serving
  hosts' `*_recvbase` snapshots — keep the newest two (`send -i` base + the live
  clone origin, which ZFS protects anyway); older ones are safe to
  `zfs destroy` (see disk-high.md cause 7).
- Owed before/with go-live: render `activation_status` on `/drift` if not already;
  the optional build-node PubSub **nudge** (B-297) just lowers latency — the 2-min
  poll is the floor and is sufficient to enable without it.
