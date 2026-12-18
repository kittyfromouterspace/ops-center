# Patroni Member Unhealthy

**Symptom:** A Patroni *follower* is absent from the cluster or not streaming, so
the `ops_infra` HA cluster has degraded — possibly to the point where it can no
longer auto-fail-over. Distinct from [Patroni Leader Absent](patroni-leader-absent.md),
which fires only when the leader/writes are affected.

This rule (`PatroniMemberUnhealthy`, B-358) was created after `server4` silently
sat out of the cluster for hours on 2026-06-22 (a recurrence of B-207), leaving
only the leader + a `nofailover` voter — no automatic failover — with no alert.

## Finding tiers

- **critical — "cannot auto-fail-over":** a leader is up but NO failover-eligible
  replica is `streaming` (eligible = role `replica`, `state == streaming`, not
  tagged `nofailover`). If the leader dies now, there is no automatic failover.
- **warning — "member ... not streaming":** a replica is present but in
  `creating replica` / `start failed` / `stopped` etc.
- **warning — "member ... replication lag":** a streaming replica is lagging past
  the byte threshold.
- **warning — "member ... absent from the majority view" (B-2525):** some
  member's own view still lists it, but a majority of voters no longer do. This
  is the raft-wedge signature (server5, 2026-11-05 and 11-07): its Patroni is
  `active` and logs "following a leader" while the cluster can't see it.
  `Convergers.PatroniMember` restarts it automatically; if the alert persists,
  check for a `ConvergerActionFailing` alert, which says why the restart did
  not work.
- **warning — "expected member absent":** only when `:patroni_expected_members`
  is configured — a configured member is missing entirely.
- **warning — "could not read Patroni topology":** the REST `/cluster` API was
  unreachable from ops_center; HA visibility is degraded (the deadman +
  [Patroni Leader Absent](patroni-leader-absent.md) still cover true DB-down).

## Likely Causes

1. **Host ENOSPC during a deploy burst (B-448 — the 2026-07-02 root cause).**
   Golden-zvol bakes transiently exhaust the pool's dataset-`available` → PG's
   WAL receiver PANICs on `No space left on device` AND the Patroni raft
   journal (same rootfs) wedges → the member key expires from the DCS. Check
   `zfs list -o avail rpool` + journalctl for the PANIC **before** assuming a
   Patroni-internal fault. Raft-wedge tell: CLOSE-WAIT pile-up with unread
   recv-Q on `:5010` + frozen mtime in `/var/lib/patroni/raft`.

   **1b. Host ENOSPC from a meili `zfs recv` (B-767 — the 2026-07-28 recurrence).**
   Same ending, different writer: the meili transport streamed a ~40 GiB
   increment onto a server4 whose post-reservation `available` was ~25 GiB. The
   sender's pool floor (B-622) only guards the *sender*; nothing checked the
   receiver, and on a `compute` host that pool also holds PostgreSQL's WAL.
   **The distinguishing tell is that the storage alerts SELF-RESOLVE** (they did
   at 03:38, 4 min after firing) while the HA loss persists for hours — so a
   quiet `/monitoring` does not mean the cause is gone. Look for
   `zfs recv -F rpool/meili_recvbase` in the journal around the PANIC, and see
   [meili-auto-sync.md](meili-auto-sync.md) for the receive-side gate.

   The **hallmark of both**: `systemctl is-active patroni` says `active` and
   Patroni logs *"I am (serverN), a secondary, and following a leader"* while
   `patronictl list` does not list it at all. The unit is lying — its raft tick
   thread died with the PANIC. Do not be reassured by the unit state.
2. **Member dropped out of the DCS / replication slot missing (B-207).** The
   member's slot was removed, the leader recycled the WAL it needed, and it can't
   resume streaming.
3. **A reinit / clone in progress.** `creating replica` is expected briefly after
   a `patronictl reinit`; only a *stuck* clone is a problem.
4. **Host down / Patroni stopped on that node.**
5. **Network partition** between that node and the leader over WireGuard.

## Diagnostic Commands

```bash
# 1. Cluster view — ASK THE LEADER. A raft-partitioned member keeps serving a
#    STALE local view over its REST API, including a false healthy state for
#    itself (2026-07-02: server4 claimed "3 members, all streaming" while the
#    leader saw 2 and had no server4 slot). Look for a missing member, a
#    non-"streaming" state, or growing Lag.
ssh -p 22 root@203.0.113.15 \
  "patronictl -c /etc/patroni/patroni.yml list"

# Cross-check every member's REST view — DISAGREEMENT between members is
# itself the raft-partition tell (B-446).
ssh -p 22 root@203.0.113.15 \
  'for ip in 10.80.3.1 10.80.4.1 10.80.5.1; do echo "-- $ip"; \
   curl -s --max-time 5 http://$ip:8008/cluster | jq -c "[.members[] | {name, role, state}]"; done'

# Or, from a laptop agent, the cluster_status MCP tool (B-350). Since B-2525
# its verdict is the MAJORITY of voters' views (leader_view: true means "a
# majority agrees", and quorum.absent_members names who dropped out). It sets
# divergent: true (+ per-endpoint views) when members disagree; the rule also
# raises a "divergent-views" warning. With fewer than a majority of views
# reachable, leader_view is false and the convergers do nothing.
#
# Raft-wedge tells ON the suspect host: `ss -ltn | grep 5010` Recv-Q at the
# backlog, CLOSE-WAITs on 5010, and a frozen mtime on
# /var/lib/patroni/raft/*.journal.

# 2. Why isn't the member streaming? (run on the affected host, e.g. server4)
ssh -p 22 root@203.0.113.14 \
  "journalctl -u patroni --no-pager -n 30"
# Telltale: 'replication slot \"serverN\" does not exist' or
#           'requested WAL segment ... has already been removed'.
```

## Automatic recovery (B-2525): two layers

A raft-wedged member (Patroni `active`, logging "following a leader", but no
longer listed by the cluster) is restarted automatically, by whichever of these
gets there first:

1. **`Convergers.PatroniMember`** (ops_center, every 2 min, rate-limited to one
   restart per 15 min per host). It acts on the majority view, through fusebox
   (`systemctl restart patroni` sudo grant). It can't reach server3 (no fusebox)
   and needs ops_center up. If it fails, `ConvergerActionFailing` pages with the
   error text.
2. **`patroni-raft-watchdog`** (on every Patroni host, every 60 s, role
   `patroni_raft_watchdog`). It always requires that the majority no longer
   lists this member, plus one of:
   - its raft journal (`/var/lib/patroni/raft/*.journal*`) is > 10 min old (the
     2026-11-05/11-07 freeze);
   - `syncobj_admin -status` gets no reply and it has been absent ≥ 3 min;
   - it has been absent continuously for 20 min, even with a fresh journal
     (2026-11-08: server5 dropped out three times in an hour with its journal
     still written; the converger healed it each time, and the watchdog is for
     when the converger can't act).

   It does nothing without a majority verdict (a restart can't fix a
   partition) and backs off 30 min after a restart. That long back-off is
   deliberate: if the restart didn't help, a human is needed. Whenever
   anything is off, its log line carries the raft view from `syncobj_admin`:
   raft leader, term, each partner's connection state (2 = connected) and
   commit lag. That's the evidence to read first.

```bash
# What the watchdog thinks right now (silent when healthy)
systemctl list-timers patroni-raft-watchdog.timer
journalctl -t patroni-raft-watchdog -u patroni-raft-watchdog --since "2 hours ago" --no-pager
/usr/local/bin/patroni-raft-watchdog            # one check; acts if warranted
cat /var/lib/patroni-raft-watchdog/last-restart  # when + why it last acted
ls -l --time-style=+%T /var/lib/patroni-raft-watchdog/absent-since  # absent since (only while absent)

# Raft's own view on this node (2 = partner connected; compare commit_idx with leader_commit_idx)
syncobj_admin -conn "$(grep -m1 self_addr /etc/patroni/patroni.yml | grep -oE '[0-9.]+:[0-9]+')" -status

# Is this member listed by the majority? (0 listed / 1 absent / 2 no verdict)
/usr/local/bin/patroni-quorum-leader --listed "$(hostname)" \
  http://10.80.3.1:8008 http://10.80.4.1:8008 http://10.80.5.1:8008; echo $?

# Pause it (e.g. for planned Patroni work on this host)
systemctl stop patroni-raft-watchdog.timer      # start it again afterwards
```

If the member is still absent after the watchdog restarted it (it logs `needs a
human` during the back-off), continue with the manual recipe below. Typically
the WAL it needs is gone and it needs a `reinit`.

## Retire the emergency freeze failsafe (B-2657)

`patroni-raft-watchdog.timer` supersedes the hand-built emergency
`b2525-freeze-failsafe.service`. The old one-shot merely ran `/bin/kill -CONT`
against a captured PID. That process is gone, and a PID could theoretically be
reused, so **never start or restart the old unit**.

Remove it with a reviewed, idempotent playbook (stop + disable the unit,
delete its fragment) instead of raw SSH edits, and run it with
`--syntax-check`, then `--check --diff`, then for real.

The play stops the stale unit before attempting any disable or removal. The
emergency unit may be transient under `/run/systemd/transient`; transient units
cannot be disabled, so the play skips that step and removes the observed
transient fragment as well as any persistent `/etc/systemd/system` copy. A real
stop failure aborts the play; only an already-absent unit is tolerated. It then
reloads systemd and clears the failed result. It deliberately does **not** mask
the unit: retirement means the definition is gone, not merely unable to start.
It also asserts `LoadState=not-found`, `ActiveState=inactive`, and no fragment
path, then checks the replacement timer is active. Once every Patroni host is
clean, run it without `--limit`; already-clean hosts should no-op.

Verify the replacement independently:

```bash
systemctl show patroni-raft-watchdog.timer -p ActiveState -p UnitFileState
systemctl show patroni-raft-watchdog.service -p Result -p ExecMainStatus -p ExecMainExitTimestamp
systemctl list-timers patroni-raft-watchdog.timer --all --no-pager
```

The timer should be `active`/`enabled`; the oneshot service should have
`Result=success` and `ExecMainStatus=0` with a recent exit timestamp. A oneshot
service being `inactive/dead` between timer runs is normal. Do not require it to
remain active. After the next host-facts pump, `failed_units` must no longer
contain `b2525-freeze-failsafe.service`.

## Remediation (B-207 recipe)

```bash
# Step 1 (low-risk): re-register the member + recreate its slot on the leader.
ssh -p 22 root@<affected-host> "systemctl restart patroni"
# Re-check `patronictl list`. If it returns to streaming with lag → 0, done.

# Step 2 (escalate ONLY if it stays stuck): the leader already recycled the WAL
# the member needs (Receive LSN frozen, Lag growing). A restart can't fix that —
# re-clone from the leader (~minutes; adds clone load to the leader).
ssh -p 22 root@203.0.113.15 \
  "patronictl -c /etc/patroni/patroni.yml reinit ops_infra <member> --force"
# Watch `patronictl list` until the member reaches state=streaming, Lag=0.
```

After recovery, confirm all expected members are `streaming` and at least one
non-`nofailover` replica is eligible (auto-failover restored). See B-207 for the
recurring root cause and B-350 (`cluster_status`) for the observability tool.

> **If the host ENOSPC'd (cause 1/1b), free space BEFORE restarting patroni** —
> a restart into a still-full pool just re-PANICs, and a `reinit` needs room for
> a full basebackup. Reclaim with the host's own primitives, not hand `zfs
> destroy`: `fusebox-ctl eval "Fusebox.Zfs.gc_goldens(keep_recent: 1)"` (then
> `0` if still short — that is the tier `Zfs.ensure_headroom/2` escalates to
> anyway, and a golden re-bakes from its content-addressed artifact).

## Self-heal (B-768, `PatroniMember` Converger)

`OpsCenter.ControlPlane.Convergers.PatroniMember` closes the action half of this
alert for the specific "unit active but absent from the DCS" case: it restarts
patroni on that host and waits for it to rejoin. It is **leader-view-gated**
(B-446 — a partitioned member's stale local view must never produce a false
"absent") and can never name the leader, so it cannot cause a failover.

It ships `:shadow` — it logs `Converger patroni_member (shadow): would converge …`
and acts on nothing. Confirm those log lines only ever name genuinely DCS-absent
hosts before graduating:

```
PATRONI_MEMBER_CONVERGER_MODE=authoritative   # off-switch: shadow | disabled
```

It does NOT cover step 2 (reinit after WAL recycling) — that stays a human call,
and it does not cover `server3` (no fusebox → no host facts → no converge path;
it is `nofailover` anyway, so its absence cannot cost an election).

## False positives / tuning

- A brief `creating replica` during a deliberate reinit will warn — expected.
- The rule ships in **shadow** (dashboard only) for a week; verify it is quiet in
  steady state before it graduates to paging (`shadow_until` → `nil`).
- Set `config :ops_center, :patroni_expected_members, ["server3", "server4", "server5"]`
  to also warn when a specific voter is missing entirely (the Server registry is
  not a reliable source for the voter set).
