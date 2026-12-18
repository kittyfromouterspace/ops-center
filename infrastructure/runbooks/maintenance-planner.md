# Maintenance Planner

**What it is:** `plan_host_maintenance` / `plan_fleet_maintenance` — two read-only
MCP tools (B-1539 slice 1) that answer *what does this host actually need, in what
order, and what goes down while it happens*.

They **plan and never act**. Every step comes back `implemented: false`. Slice 1
exists so the ordering rules can be argued about and tested before anything can
execute them.

## The question it answers that nothing else could

`host_updates_pending` says **"schedule a drain and bounce"** for every host it
fires on, because one rule covers four different situations. It cannot tell you
that server5, server6 and server7 need one `systemctl restart fusebox` and no
reboot at all.

Getting that wrong in the expensive direction books an unnecessary maintenance
window per host. In the cheap direction it is the 83-day kernel gap that killed
server4 on 2026-09-03.

```
plan_fleet_maintenance()          # the ordered queue
plan_host_maintenance(server5)    # one host, in full
```

## The ladder

The plan picks the cheapest rung that clears what is actually pending:

| rung | fires when | who performs it |
|---|---|---|
| `review_config` | `.dpkg-dist` / `.ucf-dist` pending | **human** — a config diff is a judgement call |
| `apply_updates` | `upgradable_count > 0` | slice 3 (needs a new Fusebox primitive + sudoers) |
| `restart_units` | `services_need_restart` non-empty | slice 2 (primitive exists) |
| `reboot_host` | `kernel_stale` or `reboot_required` | slice 4/4b: an approved `reboot_host` proposal (`server`, `prerequisites_attested: true`, `accept_downtime: [slugs]`; `dry_run: true` to only check) recomputes the plan and every precondition. A live reboot needs `REBOOT_RUNG_MODE=authoritative` on ops_center (default refuses `:reboot_actuation_disabled`): `Fusebox.HostReboot` schedules `systemctl reboot` 60 s out under the fleet lease (60 min TTL); `RebootVerify` polls every 30 s and releases the lease on a NEW boot_id + every replica on the host heartbeating healthy. Not verified within 30 min → `Maintenance: REBOOT … NOT VERIFIED` in the logs and the lease is KEPT until its TTL (no other host enters maintenance). |

A reboot restarts everything, so `restart_units` is dropped when a reboot is
already planned. A host whose only pending work is `review_config` gets **no**
machine steps — and no `verify` step either, since there is nothing to verify.

## Reading the output

* **`rung`** — the highest rung needed, or `"converged"`.
* **`actionable`** — `false` when `blockers` is non-empty. The `rung` is still
  reported so you can see what it *would* be.
* **`blockers`** — the plan is refused. Fix the blocker; do not work around it.
* **`cautions`** — does not block, but changes the budget (single-homed services,
  in-flight builds, pinned-VM config loss).
* **`human_prerequisites`** — steps an agent must never perform, listed rather
  than silently skipped.

## Blockers, and the outage each one prevents

| blocker | why |
|---|---|
| `stale_host_fact` / `no_host_fact` | Acting on a frozen row risks rebooting a host that was already rebooted. A silent host is `HostSilent`'s problem — fix the reporting first. |
| `server_not_online` | Maintenance assumes a host serving normally. **Never leave a host `:draining` across a reboot** — a draining host's guests self-drain instead of completing their first secret bootstrap, and come back in a recycle loop (2026-09-03, other_app on server4). |
| `patroni_unreachable` | This host runs Patroni and we could not confirm who leads. Refuse rather than guess: a reboot on the leader forces an unplanned promotion. |
| `patroni_divergent` | Members disagree about membership — the raft-partition tell (B-446). Trust `patronictl` on the leader, not a cached `cluster_status`. |
| `no_switchover_candidate` | This host leads and no other member is `streaming` at lag 0 without `nofailover`. server3 is `nofailover` by design (B-119: cross-glibc collation hazard, REINDEX before any emergency promotion). |
| `compute_peer_unhealthy` | Both compute hosts carry every project and DNS round-robins, so losing both is 100% down, not 50%. Never two at once. |
| `patroni_quorum_at_risk` | A raft voter with another member already down. |

## Freshness — two bounds, two behaviours

Both are lifted from `HostUpdatesPending` so the planner and the rule cannot
drift apart.

* **Host fact older than 300 s → BLOCKS.** The pump posts every ~60 s.
* **`package_scan_age_s` older than 3 h → demotes, does not block.**
  `services_need_restart`, `config_review_pending` and `upgradable_count` become
  **unknown** rather than empty, and a `package_scan_stale` caution is raised.
  `kernel_stale` / `reboot_required` come straight from the host and are still
  trusted.

> A scanner that died three weeks ago still ships a perfectly parseable file full
> of numbers that were true then. If you see `package_scan_stale`, fix
> `fleet-package-scan.timer` before believing any count.

## Fleet ordering

Not a preference list — a constraint set, applied in priority order:

1. converged hosts are omitted;
2. blocked hosts are separated out (owed a decision, not a slot in the queue);
3. **the Patroni leader goes last**;
4. compute hosts are serialised against each other;
5. otherwise cheapest rung first.

`concurrency` is **1**, stated rather than assumed. B-1043 is why: a per-process
rate limit is not a fleet bound — both ops_center replicas ran a converger and
each correctly believed it was within budget, 46 s apart.

**Halt the campaign on the first failed verify.** One host mid-maintenance is a
known state; two is not.

## What the planner will never do

* **Run Ansible.** `ansible_apply` is in `Policy.@forbidden_action_tools`. A
  reboot plan emits `apply_nftables_role` as a human prerequisite instead — a
  boot-time nftables load failure leaves a host with no firewall, no NAT and no
  cross-server VM forwarding while every other unit looks healthy, which is what
  server4 booted into on 2026-09-03.
* **Drive Patroni.** Single-writer by design; `Convergers.PatroniMember` owns it
  under a much narrower condition.
* **Drain a host for a reboot.** The reboot stops the VMs anyway.

## Restarting `fusebox.service` itself — the mechanism already exists

`fusebox.service` is the unit server5/6/7 actually need restarted, and an RPC
*into* fusebox telling it to restart itself looks impossible at first glance. It
is not: `Fusebox.Systemd` routes a self-action through `schedule_self_action/2`,
which runs

```
sudo systemd-run --on-active=2 systemctl restart fusebox
```

so the RPC **returns before the local BEAM dies**. This is the same path
bare-metal fusebox deploys already use (`ControlPlane.apply_version_bare_metal`),
and the sudoers grant for it has been in the `fusebox` role all along.

It is already hardened, and by an incident rather than in theory:

* **`SelfRestartGuard`** — 90 s single-flight plus a circuit break at 5 restarts
  in 10 minutes, written after B-097 put ~13 restarts through this path in 10
  minutes, each one blanking the control plane and tipping Patroni into a
  self-demote. Its state lives on disk precisely so it survives the restart it is
  gating.
* **A host-load defer** — a self-restart is declined when loadavg is above
  `load_factor × cores`, and retried on the next tick.

What `Convergers.ManagedUnit` excludes is fusebox as an *autonomous* converge
target — a daemon restarting itself on a control-plane instruction with no human
in the loop. That is a different question from whether an operator-approved
maintenance step may restart it, and slice 2 should reuse this path rather than
invent a transport.

## Verifying by hand

The planner's `verify` step lists the checks. Ask the lowest truth directly,
never the ~60 s pumped fact — a fact-based verify reads the pre-change state and
reports a working change as failed:

```bash
uname -r                                          # the NEW kernel
systemctl list-units --state=failed --no-legend   # expect EMPTY
nft list ruleset | wc -l                          # a failed nftables means no firewall
zpool status -x                                   # "all pools are healthy"
patronictl -c /etc/patroni/patroni.yml list       # replica back to streaming, lag 0
fusebox-ctl list                                  # VMs re-adopted
needrestart -b -r l                               # for a restart_units plan
```

See also [`host-updates-pending.md`](host-updates-pending.md), which this
automates, and [`falco-stale.md`](falco-stale.md) for why `--tags falco` is not a
safe way to re-apply a role mid-maintenance.
