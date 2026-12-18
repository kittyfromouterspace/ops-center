# Runbook — `managed_service_down`

**Rule:** `OpsCenter.Monitoring.Rules.ManagedServiceDown` (B-823)
**Tier:** `:notify`, scoped per `(service, host)`
**Fires when:** a row in the `managed_services` registry is declared to run on a
host and is not live there.

---

## What this is

One generic rule for everything that is **not** a `Project`. Before it, each
non-Project thing was covered by a bespoke mechanism written after it broke —
B-698's hardcoded unit list, B-590's raw VM inventory, and nothing at all for
chat-service, which was then down on both nodes for ~25 h with every indicator green.

The registry (`managed_services`) is the declaration; observation stays with
whoever already sees the thing. This rule only compares the two.

Severity follows the row's `criticality`: `high → critical`, `normal → warning`,
`low → info`.

## First: read the row

The alert metadata carries the row's `recovery` field. **Read it before doing
anything else** — for several services, restarting is not sufficient:

```
mcp: list_managed_services   (or)   psql: SELECT * FROM managed_services WHERE name = '<name>';
```

The classic trap is B-818: restarting the chat-service VM does **not** restore the
service, because its rendered config lives on the rootfs the restart recreates.
The `recovery` field says so.

## By kind

**`:host_unit`** — judged by `HostFact.services.units[<name>] == "active"`.

```sh
ssh -p 22 root@<host>
systemctl status <name>
journalctl -u <name> -n 50
```

`inactive` counts as down, not just `failed`: a unit that was stopped or masked
reads `inactive`, and is just as much an outage (B-698).

**`:pinned_vm`** — judged by the VM name appearing in kernel truth.

```sh
ssh -p 22 root@<host>
fusebox-ctl list | grep <name>
systemctl status <name>-vm         # the launcher unit, if there is one
```

Remember the launcher units are `Type=oneshot` + `RemainAfterExit=yes`, so
`systemctl is-active` says nothing about whether the VM exists (B-726). Trust
`fusebox-ctl list` and the process table, not the unit.

## Meilisearch rolling: an info finding, not an outage

`meilisearch.service` stops on purpose: every activation roll restarts it onto a
new clone, and a re-seed keeps it down while the full send runs. Both first put
the host's `meili-local` into HAProxy maintenance, and search is then served by
the peer. While a host is gated out like that, a stopped Meili there is reported
once, as **info**: "Meilisearch on serverN is out of rotation on purpose". It is
not reported as a critical "not live", and `ControlPlaneUnitFailed` leaves it out.

- Check what is happening with
  `OpsCenter.ControlPlane.MeiliReplication.activation_status()` (phase per host),
  or with `meili_transport_status()` on the build box for a re-seed.
- If Meili is down and the host is NOT gated out, the alert stays critical.
  That is a real outage.
- If the host's pool state cannot be read, the alert also stays critical.
- A host left gated out too long is `meili_activation_lag`'s job, not this rule's.

## When the rule says nothing

Two states are deliberately reported as **unknown**, not down, so the rule never
manufactures an outage:

* **stale host facts** — a `HostFact` row older than 300 s means the host stopped
  reporting. That is a reporting problem (`FuseboxHostHealth` /
  host-facts-stale), not evidence the unit died. Judging on a frozen row is the
  B-147 lesson.
* **kernel truth unavailable** — `RunningVms.gather/0` RPCs every fusebox node; a
  blip must never produce a fleet-wide "everything is down", so `:pinned_vm` rows
  are skipped entirely for that tick.

If you expect a finding and get none, check those two before assuming the rule is
broken.

## Kinds not yet evaluated

`:timer`, `:data_service` and `:external` can be **declared** but are not yet
judged — their observation lands with B-828 and the Tier-2 work. They are skipped
explicitly rather than defaulting to healthy, because a rule that silently
reports "live" for something it cannot see is worse than one that says nothing.

Backups (`:timer`) are covered today by `backup_stale` (B-821) — see
`backup-stale.md`.

## Retiring a service

Set `enabled: false` on the row. **Do not delete it** — deleting loses the
recovery note and the fact that we ever ran the thing, which is exactly the
knowledge this registry exists to keep.

---

# Runbook — `undeclared_vm` (the mirror case, B-826)

`managed_service_down` asks *"is everything we declared alive?"*. That only ever
finds problems with things somebody already thought to write down.
`undeclared_vm` asks the opposite: **is everything alive something we declared?**

Fires at `:info` — a hygiene signal, deliberately not a page.

## What it means

A Firecracker VM is running (kernel truth, `running_vms`) that matches neither a
Project nor a `ManagedService` row for that host. It is one of three things:

1. **Something that should be managed and is not.** This is the chat-service case:
   `running_vms` returned it with `project: null, registered: false` for weeks,
   and four days later it was down on both hosts with no alert. Fix: add a
   `ManagedService` row with liveness + `recovery` (see B-825's seed).
2. **Something that should not be running** — a forgotten test VM, a leftover
   from a manual experiment. Fix: stop it.
3. **Genuinely known and deliberately unmanaged.** Fix: declare it
   `kind: :ignored` with an `owner` and a `recovery`/note saying why.

## Do NOT silence it in source

The whole point of `:ignored` being a row is that the silence carries an owner
and a reason, and can be changed without a deploy. A name in a source-level
exclusion list is the same mistake B-824 existed to fix — the declaration of what
matters belongs in the database, not in the daemon.

## A declared VM on the wrong host still fires

Declarations are per-host. `chat-service` declared for `[server4, server5]` appearing
on server6 IS drift, and worth knowing. An `:ignored` row with an EMPTY `hosts`
list means "anywhere", which is the escape hatch for genuinely host-agnostic
things.

## Expected steady state: silent

Measured on the live fleet 2026-07-30 — 18 running VMs, the only two unregistered
being chat-service on server4/5, both declared by B-825. **Residue zero.**

If this rule becomes chatty, the answer is a declaration or an `:ignored` row,
never a threshold. An always-amber hygiene signal teaches people to ignore
hygiene signals — exactly what happened to the permanently-DOWN `be_build_agent`
backend (B-819).

## If it says nothing when you expect a finding

The kernel-truth scan fails **silent**: if no fusebox node answers, the rule
reports nothing rather than declaring the whole fleet undeclared. Check
`running_vms` returns data before assuming the rule is broken.

## `restart_managed_unit` — a fenced restart for a running-but-wedged unit (B-3220)

`restart_host_unit` is deliberately fenced to units a package upgrade left
owing a restart; it refuses pgbouncer or meilisearch with `unit_not_owed`. The
sibling action `restart_managed_unit` is the agent primitive for a DECLARED unit
that is running but stuck (connection-slot exhaustion, an indexing stall).

Its fence is the ManagedService row: the unit must be `kind: :host_unit`,
enabled, name the target host, and carry `agent_restartable: true`; `patroni`
and every other non-opted-in row are refused. `restart_mode: :stop_start` is
used where a plain restart does not clear the wedge (Meilisearch), and
`max_restarts_per_hour` stops a noisy loop. One host at a time under the fleet
maintenance lease, verified with `systemctl is-active` against systemd. Human
approval rides on the proposal: this action is NOT auto-approved by policy.

## `undeclared_unit` — the same rule for host UNITS (B-836)

**Rule:** `OpsCenter.Monitoring.Rules.UndeclaredUnit`. Same shape, same `:info`
severity, same "declare it, stop it, or `:ignored` it" response.

`ControlPlaneUnitFailed` could never answer this: since B-824 its watch-list
comes *from* the declarations, so every unit it can see is already declared and
the residue is always empty — not because the answer is empty, but because the
feed could not express it. Fusebox now reports the whole running-service set,
each entry carrying systemd's `FragmentPath`.

### The finding tells you where the unit came from

* `locally installed: /etc/systemd/system/x.service` — **we** put it there. An
  Ansible role, or somebody's hands.
* `distro package: /usr/lib/systemd/system/x.service` — apt put it there.
  Usually furniture; occasionally a real asymmetry (see `epmd` below).
* `no unit file — transient or generated` — a systemd generator or a runtime
  unit.

### Why the filtering is in ops_center, not fusebox

Fusebox applies **no** policy: it reports everything. The obvious alternative —
have the daemon report only "interesting" units — is the mistake B-824 exists to
correct. The fleet's notion of furniture would live in daemon source, changing it
would need a fleet-wide deploy, and you could not see *why* something was or was
not reported without reading that source.

It also would not have worked. `epmd.service` runs on server6/7 and nowhere
else, and lives in `/usr/lib` — a vendor-path filter would have dropped exactly
the asymmetry the rule exists to raise.

So the ~18 base-OS units are **declared** `kind: :ignored`, `hosts: []`, in
`OpsCenter.Release`'s `@base_os_units`. Adding one is a seed change — edit the
list and deploy. `OpsCenter.Release.migrate/0` seeds automatically (B-3215), and
the deploy log carries a one-line `added/updated/failed` diff. The `eval` form
is only a fallback for re-seeding a running node without a deploy:

```
bin/ops_center eval "OpsCenter.Release.seed_managed_services()"
```

### Templated units

systemd reports the TEMPLATE's path for every instance, so one row named
`user@.service` covers `user@0`, `user@1000` and anything future. Declare the
template, never the instance.

### The three residues found when this shipped, and what they were

Recorded because each is a worked example of a different resolution:

| Unit | Where | Resolution |
|---|---|---|
| `falcoctl-artifact-follow.service` | server4, server5 | **A real bug.** The `falco` role masks it, but `masked` only prevents *starting* — it had been running since 2026-06-23, five weeks, a Falco auto-updater we had explicitly disabled still free to pull artifacts from the network. The role now also sets `state: stopped`. |
| `node_exporter.service` | server5, server3 | **Removed.** B-170 retired the metrics query path and nothing scraped it, but the retirement was never made reproducible, so the exporter kept listening on `:9100` for no consumer. The `common` role now stops and removes it. |
| `epmd.service` | server3, server4, server6, server7 | **Declared `:ignored`.** `erlang-base` is installed from apt on the build hosts and on server4 (the `build_server` role host — B-3216), and Debian ships epmd socket-activated; server3 picks it up via the Patroni/backup tooling layer. Not load-bearing — every BEAM here runs its own. Deliberate, a consequence of the host class/role. |

Note that none of the three was found by anything before this rule, and two of
them had been true for over a month.

### Expected steady state: silent

Clean once the `falco` and `common` roles have run and the seed has been
re-applied. Until then the rule is in `:shadow` — the first notify should be
about the fleet, not about the rollout.

### If it says nothing when you expect a finding

Same fail-silent discipline as the VM half: a host that reports no
`running_units` (an older fusebox, or a failed scan) produces nothing rather
than being declared full of undeclared services. Check `host_facts` carries a
`running_units` section for that host first.

---

## The action half: `ManagedUnit` converger (B-827)

Detection without action is a **reconciliation gap**, not a monitoring feature
(manifest §2.12). server6's haproxy sat `failed` for a week, cutting every VM on
the host off the control-plane `:443` hairpin; recovery was one `systemctl
restart` that nobody was there to run. `Convergers.ManagedUnit` is that restart.

### What it does

Declared, enabled `:host_unit` reports a state other than `active` on a FRESH
host fact → `Fusebox.Systemd.action(:restart, unit)` → verify by asking fusebox
`is_active` **directly** (the pump is ~60 s; a fact-based verify would read the
pre-restart state and call a working converge failed).

### Off-switch

`MANAGED_UNIT_CONVERGER_MODE` = `shadow` (default) | `authoritative` | `disabled`.
Read every tick, so a flip takes effect within ~2 minutes. Per-service, set
`enabled: false` on the `ManagedService` row — a parked declaration is never
converged.

### Two units it deliberately does not touch

Both are single-writer questions (§4 invariant 1), not oversights.

* **`patroni.service`** — `Convergers.PatroniMember` (B-768) already converges it
  under a much narrower condition (unit active but absent from the raft DCS). Its
  registry row says outright: do not blind-restart, a restart on the leader
  triggers a failover.
* **`fusebox.service`** — the converge primitive is an RPC *into* fusebox. A dead
  fusebox cannot be restarted this way, and a live one restarting itself on a
  control-plane instruction is the self-restart storm of B-097/B-235.

### Units fusebox will not restart

`Fusebox.Systemd` validates every action against an allow-list — the
blast-radius fence that stops a compromised or buggy control plane driving
arbitrary systemd on every host.

**Ask the host, do not guess** (B-850):

```
fusebox-ctl eval 'Fusebox.Systemd.allowed_services() |> IO.inspect()'
```

Two units are deliberately excluded, and these are decisions rather than gaps:

* **`falco-modern-bpf`** — circularity. The security daemon that watches the
  control plane must not be restartable by it. B-851 (an updater silently
  swapping Falco's rules for five weeks) is the live argument for keeping that
  surface small.
* **credential-bearing tunnels** (e.g. a project node pull tunnel) — low value,
  and a restart may need a human.

Restart those **by hand** on the host.

Anything excluded is still diagnosed, with `convergeable: false`, so it shows as
"down, and this converger may not act" rather than vanishing. A bound that hides
what it excluded reads as coverage it does not have.

A host whose allow-list **cannot be read** contributes `convergeable: false` for
every unit. "I do not know whether I am allowed" must never read as "I am
allowed", so an unreachable or older fusebox makes this converger decline rather
than act.

> The list is queried per host, never mirrored. The first cut of `ManagedUnit`
> kept a copy in ops_center source and it was wrong within a day — transcribed
> from a truncated read, it omitted `meilisearch`, so the converger would have
> declined to restart a unit fusebox was perfectly willing to restart. If you
> find yourself about to hardcode this list somewhere, that is the reason not to.

### Bounded attempts — read this before raising the cap

Two independent bounds, because server6's haproxy burned its 5-restart systemd
budget in **under a second** and then stayed failed for a week:

* **one restart per unit per 10 minutes** — this can never resemble a start-limit
  burn;
* **3 consecutive attempts per divergence**, then it stops and logs
  `has had N restarts without recovering — this needs a human`. The alert stays
  open.

A unit that has not recovered after three spaced restarts will not recover from a
fourth. If you see the give-up line, the unit needs diagnosis, not more restarts:
`journalctl -u <unit> -n 100` on the host. The counter resets when the unit
recovers, so the next unrelated failure gets a full budget.

### Not covered: `:pinned_vm`, `:timer`, `:data_service`

* **`:pinned_vm`** — B-726 already ships a host-side watchdog for chat-service
  (`chat-service-vm-watchdog.timer`, role `chat-service_host`) that restarts the VM when
  the unit claims `active` and the VM is absent. A control-plane converger doing
  the same thing would be a **second writer** for one divergence class. Unifying
  them trades fail-independent local repair for `/drift`-visible repair, which is
  a real trade and needs its own decision — see the B-827 ticket.
* **`:timer`** — deliberately out of scope: re-running a failed backup
  automatically can mask a real fault. Alert only (`backup_stale`,
  `backup_archive_stale`).
* **`:data_service`** — Patroni and Meili have their own convergers.
