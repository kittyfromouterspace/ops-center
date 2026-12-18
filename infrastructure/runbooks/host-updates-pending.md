# Host Updates Pending

**Symptom:** A host has packages installed that it is not running — its live kernel differs from the newest one in `/boot`, and/or the distro's reboot-required marker is set. It needs a scheduled bounce.

Nothing is broken at the moment this fires. This is owed work, not an incident,
and it stays active until the host is actually rebooted.

## Likely Causes

There is only one, and it is structural rather than a fault:

1. **`unattended-upgrades` installs; nothing reboots.** The fleet has no reboot
   policy, so activated fixes and installed fixes drift apart indefinitely. On
   2026-09-03 server4 had been running `7.0.0-22-generic` for **83 days** with
   `7.0.0-30-generic` on disk, and died of a kernel Oops in the swap-cgroup
   teardown path (`lookup_swap_cgroup_id` → `BUG: scheduling while atomic`) that
   left mm locks held: an unbounded D-state pile-up, load 351 at 12% CPU, sshd
   refusing every source. Every other host was behind at the same moment.
2. **A non-kernel package needs a restart** (libc, dbus, systemd). Same remedy;
   `reboot_required_pkgs` in the alert metadata names them.

## Diagnostic Commands

```bash
# What the host itself reports (this is what the rule reads)
sudo -u postgres psql -d ops_center -c "
  SELECT server_name, kernel_stale, reboot_required,
         updates->>'kernel_running'   AS running,
         updates->>'kernel_installed' AS installed,
         now() - collected_at         AS fact_age
    FROM host_facts ORDER BY server_name;"

# Straight from a host
uname -r                                    # running
ls -1 /boot/vmlinuz-* | sort -V | tail -1   # newest installed (VERSION sort:
                                            # -30 must beat -9, which plain
                                            # string sort gets backwards)
cat /var/run/reboot-required.pkgs 2>/dev/null

# Is this host the Patroni leader? (changes the procedure — see Remediation)
patronictl -c /etc/patroni/patroni.yml list

# Does anything run ONLY here? Those projects go fully down for the window.
echo "show servers state" | nc -U /var/run/haproxy.sock | awk 'NR>2 {print $2, $4, $6}'
```

## Restart-required, and why it is not the same as reboot-required (B-1071)

`/var/run/reboot-required` is set only by packages that explicitly ask for it —
kernel, libc, dbus, systemd. **Most library upgrades set nothing.** On
2026-09-01/02 this fleet installed `libssl3t64`, `openssl`, `libgcrypt20`,
`libpam0g`, `zlib1g` and `libevent` with no marker written, while haproxy,
postgres, pgbouncer and Meili all kept the superseded library mapped until their
next restart. Every signal we had read green.

`needrestart` measures exactly that, and until B-1071 it was installed on
server3 (a cloud image) and on none of the four bare-metal hosts — so the one
host that could detect it was the one that matters least.

It is installed as a **sensor only** (`$nrconf{restart} = 'l'`). It must never
be allowed to act: its automatic mode will happily restart postgresql and
haproxy from an apt hook at 06:00, with no drain, no Patroni switchover, and no
idea that `coding_agent` has exactly one backend.

```bash
# What needs restarting, and why
needrestart -b -r l

# The scan the host fact reads (hourly, out of band — see below)
cat /var/lib/fusebox/package-status.json
systemctl list-timers fleet-package-scan.timer
```

**Fix:** restart the named services deliberately, in dependency order, treating
each like any other service bounce — switch the Patroni leader away before
restarting postgres, and check HAProxy backend counts after. A host reboot also
clears it, and is usually the simpler answer when a kernel bounce is owed anyway.

### Why the scan is out of band

`Fusebox.HostFacts.updates/0` runs every ~60s and is restricted to file reads.
An `apt`/`dpkg` call there takes seconds and can block on the dpkg lock while
unattended-upgrades holds it — a package manager in the hot path of the liveness
pump. So `fleet-package-scan` (roles/common) asks the expensive questions hourly
and leaves the answer in `/var/lib/fusebox/package-status.json`; the pump reads
that file.

**`package_scan_age_s` is part of the contract.** A scanner that died three
weeks ago still leaves a perfectly parseable file full of numbers that were true
then. Rules ignore anything older than 3h rather than believing it — if this
alert's metadata shows a large `package_scan_age_s`, fix the timer first and
disregard the counts.

## Config left for review (`.dpkg-dist`)

When a package ships a new version of a conffile we have modified, dpkg keeps
ours and writes theirs alongside as `.dpkg-dist`. That is the moment our config
and upstream's diverge, and nothing used to look at it.

This is the safety net that let application version pins go away (B-1071 unpinned
Falco, which had sat on 0.43.1 while 0.44.1 shipped). The package is free to
roll; if its config moved, we are told to review the diff instead of silently
running old config against a new binary.

```bash
find /etc -name '*.dpkg-dist' -o -name '*.ucf-dist' -o -name '*.dpkg-new'
diff -u /etc/falco/falco_rules.yaml{,.dpkg-dist}
```

**Fix:** review the diff, fold anything wanted into the role in this repo (so it
is reproducible and reviewable), re-run the role, then delete the `.dpkg-dist`.
Do not edit the live file and leave the repo behind — that is how the Falco
ruleset drifted across three of four hosts in the first place (B-851).

## Planning it, instead of reading this under pressure (B-1539)

This runbook is now also a computed answer. `plan_host_maintenance(<host>)` over
MCP returns the rung this host actually needs, the order, the preconditions, and
what goes down — read-only, and it never acts.

It exists because the alert above cannot distinguish the four cases it fires on:
it says "schedule a drain and bounce" whether the host needs a kernel reboot or a
single `systemctl restart`. See
[`maintenance-planner.md`](maintenance-planner.md).

### Is this host a `server` or a `vm`? (B-3043)

Check `list_servers` → `host_type` first; it decides who can carry out the plan.

* **`server`** (server4–7): fusebox-backed. Every rung below has an agent path
  through approved proposals (and the reboot campaign).
* **`vm`** (server3, vm2): no fusebox executor. The plan still lists the owed
  work, but carries a `no_fusebox_executor` blocker with `host_type: vm` and is
  never actionable for an agent. A human carries out the steps below over SSH
  (`ssh -p 22 root@<public ip>`; vm2 uses port 22). For **server3** reboot it
  only while no `server`-type Patroni member is in maintenance: it is one of the
  three raft voters, and two down at once loses quorum. The reverse is enforced
  in code (B-3047): while server3 is down or not streaming, the reboot wave
  refuses server4/server5 with `raft_quorum_at_risk`, at preflight and again at
  the moment of dispatch. `Convergers.PatroniMember` never targets a `vm`
  (its fix is a fusebox RPC); server3's `patroni.service` restart is this
  manual recipe.

### The reboot wave: one call instead of this runbook (B-3041/B-3042)

For kernel reboots on `server` hosts, start a wave instead of walking the
steps by hand:

* `start_reboot_wave` (MCP, `dry_run: true` by default) runs every
  precondition for every host owing a reboot and records a verdict per host:
  `passed`, `refused` (with its code, e.g. `patroni_switchover_required`,
  `nftables_not_attested`, `dispatcher_refused`) or `excluded` (a `vm`).
  Nothing reboots.
* `start_reboot_wave` with `dry_run: false` starts the ONE real wave. It
  needs `REBOOT_RUNG_MODE=authoritative`, and is refused otherwise. It first
  raises ONE `reboot_wave` proposal on /approvals naming every host and the
  order (B-3046). **That is the only click.** Once a person approves it, the
  wave's per-host `reboot_host` proposals are approved by policy
  (`Agent.WaveReboot`; never if the gate was approved by policy itself), and
  the wave walks one host at a time in fleet order. It dispatches each host,
  waits until it runs the new kernel and the fleet lease is free, then moves
  on. Rejecting the gate aborts the wave before any host. Calling it again
  resumes the active wave; it never starts a second one.
* **Quiet window (B-3044).** Before raising a host's reboot, and again at the
  moment of dispatch, the wave checks that nothing a reboot would kill is in
  flight on that host: `build_in_flight`, `deploy_in_flight` (a replica not
  converged), `backup_in_flight` (an ops_center `DatabaseBackup`, Patroni
  voters only), `tenant_job_running` (a tenant Oban job executing on one of the
  host's VMs for 60 s or more, read through the `<slug>_ro` role), or
  `tenant_jobs_unreadable`. The host is HELD, not refused: the wave re-checks
  every tick and logs each new blocker once. After 3 h it aborts with
  `quiet_window_timeout` naming the blocker. That is the cue to finish or
  pause that work (e.g. a long example_app reparse) and start the wave again.
  Tenants that are not query-enabled are listed as `UNVERIFIED` in the
  evidence. The dry run shows a busy host as `waiting`.
* An aborted wave raises the **`reboot_wave_aborted`** alert (notify), naming
  the host and the reason; it clears when a newer real wave starts.
* Watch it on **/reboot-waves** or with `reboot_wave_status`.
* **Aborted?** The wave stopped at the first failed assertion and the next host
  was never touched. Read `abort_reason`, fix the cause, and start again: the
  new wave is built from live facts, so hosts already on the new kernel are not
  targets and cannot be rebooted twice.

**The Patroni leader (B-3045).** The wave switches it over itself, after its
reboot is approved and before the reboot dispatches: a majority view, a
streaming lag-0 candidate that is not `nofailover`, an active replication slot,
then `POST /switchover`, verified when the majority names the new leader. The
host counts as done only once it is back as a streaming replica at lag 0.
`Convergers.PatroniMember` stands down meanwhile. Refusal codes:
`no_switchover_candidate`, `replication_slot_inactive`/`_missing`,
`no_majority_view`, `patroni_divergent`, `no_restapi_credential` (set
`PATRONI_RESTAPI_PASSWORD` on ops_center to the vault's
`vault_patroni_restapi_password`), `switchover_not_verified`. Do NOT also run
Step 2 by hand while a wave is active. `vm` hosts are always excluded; follow
the section above for them.

A `vm` that is missing from `host_facts` entirely is not reporting. Run
`ansible-playbook -i inventories/production/hosts.yml
playbooks/deploy-host-facts-reporter.yml` (`--tags project-nodes` for vm2).

## Remediation

Bouncing a host is routine, but the ORDER below is not optional — each step
exists because skipping it cost an outage.

### Step 1 — apply the `nftables` role FIRST

```bash
ansible-playbook -i inventories/production/hosts.yml --limit <host> \
  playbooks/site.yml --tags nftables
```

That play covers the `server` hosts only. server3 takes
`playbooks/sentinel.yml --tags nftables`, and a project node (vm2) takes
`playbooks/site.yml --tags project_node_baseline` (its inbound default-deny
lives in that role). `--tags nftables` against either matches no play and
reports success while checking nothing.

A boot-time nftables load failure leaves the host with **no firewall, no NAT and
no cross-server VM forwarding**, while every other unit looks healthy — this is
what server4 booted into on 2026-09-03. The role now renders `iifname`/`oifname`
for every interface except `lo` and the WAN device, so the ruleset loads before
systemd-networkd and WireGuard have created theirs. Landing that on the host
*before* the reboot is the difference between a clean boot and a silent one.

### Step 2 — move the Patroni leader off, if it is here

```bash
patronictl -c /etc/patroni/patroni.yml switchover --leader <host> --candidate <peer> --force
patronictl -c /etc/patroni/patroni.yml list   # confirm the new leader, lag 0
```

A planned switchover beats letting the reboot force an unplanned promotion.
Confirm the candidate is `streaming` with lag 0 and an active replication slot
first, and never pick a member tagged `nofailover` (server3).

### Step 3 — do NOT drain across the reboot

`Server.status = :draining` makes the heartbeat response carry `drain: true`,
and a guest that receives it self-drains **instead of completing its first
secret bootstrap**. A host left draining across a reboot therefore comes back
with VMs that boot, sit idle, and get recycled by the reconciler in a loop. On
2026-09-03 `other_app` looped exactly this way on server4 until the host
was set back to `:online`, at which point its boot token was consumed within 13
seconds.

Drain to quiesce heavy queues on a host that is **staying up**. For a reboot,
skip it — the reboot stops the VMs anyway.

### Step 3b — check the host can actually be recovered if the boot fails

Two things decided whether server3's 2026-09-03 reboot cost 3 minutes or 45:

* **Is there an escape hatch?** The whole fleet shipped `GRUB_TIMEOUT=0` with
  `GRUB_TIMEOUT_STYLE=hidden` — no menu, and no window to reach one. When the
  boot hung there was nothing to fall back to but frame-perfect key-mashing on a
  console. The `common` role now sets a 5-second visible menu fleet-wide
  (`common_grub_timeout`), which also makes GRUB's own `recordfail` 30-second
  menu useful after a failed boot.
* **Can any unit block forever?** `cloud-init-network.service` shipped
  `TimeoutStartUSec=infinity`. An unbounded unit is not a slow boot, it is a host
  that never comes back. Check before rebooting something unfamiliar:

```bash
systemctl show <unit> -p TimeoutStartUSec --value      # "infinity" is a trap
systemd-analyze blame | head                           # what dominates boot
journalctl -b | grep -i "ordering cycle"               # see below
```

**Ordering cycles delete jobs silently.** server3's journal carried
`network.target: Found ordering cycle: network-pre.target/start after
nftables.service/start after wg-quick@wg0.service/start`. systemd resolves a
cycle by DELETING one of the jobs — the mechanism behind server4 booting with no
firewall at all. A host reporting `degraded` with an EMPTY `systemctl --failed`
is the tell. The obsolete nftables/wg-quick drop-in that caused it is removed by
the `nftables` role.

**cloud-init exists only on the KVM guest (server3).** The bare-metal hosts do
not have it. It is disabled there after provisioning
(`/etc/cloud/cloud-init.disabled`, `common_disable_cloud_init`) because the host
is Ansible-provisioned and long-lived, so cloud-init has no remaining job — and
its units are bounded regardless, so re-enabling it cannot re-introduce an
unbounded boot blocker. Networking does not depend on it: dhcpcd brings eth0 up
~8s into boot and `/etc/netplan/50-cloud-init.yaml` persists. Result: server3's
boot went from **1 min 33 s to 9.8 s**.

**A stale `hosts:` pattern is worse than a missing play.** `sentinel.yml`
targeted `patroni_witness`, a group B-206 dissolved. It matched nothing and
reported success, so server3's firewall went unmanaged for months and kept
config the rest of the fleet had moved past. If a host looks like it is
drifting, check that some live play actually selects it:

```bash
ansible-inventory --host <host>                          # which groups?
ansible-playbook <play> --limit <host> --check --diff    # "no hosts matched"?
```

### Step 3c — the security probe must survive the kernel you are about to boot (B-1441)

A BPF-based service (falco) is not just "restarted by a reboot" — its eBPF
probe is re-verified **by the new kernel** at start, and verification rules
change between kernels. An engine a release or two behind the kernel can fail
hard: on 2026-10-29 the morning reboot wave activated `7.0.0-42` on three hosts
and every one of them fell into a `falco-modern-bpf` crash loop
(`prog 'signal_deliver': failed to load: -13`), ~1400 restarts per host, until
the engine reached 0.45.1. The alert board flapped
`ControlPlaneUnitFailed`/`ManagedServiceDown` the entire time. Hosts still on
`7.0.0-38` were untouched — the probe verifies there.

**Before rebooting a wave into a new kernel:**

1. Is the falco pin (`falco_version`, `roles/falco/defaults/main.yml`) current
   on every host that will get the kernel? Land the engine bump FIRST if it is
   behind apt's candidate — see [`falco-stale.md`](falco-stale.md).
2. Canary ONE host into the new kernel and let falco soak before the rest:

```bash
# on the canary, after its reboot; expect: active, 0 restarts, no verifier errors
systemctl is-active falco-modern-bpf
systemctl show falco-modern-bpf -p NRestarts --value
journalctl -u falco-modern-bpf -b --no-pager | grep -m2 'failed to load'
```

3. Only then run the rest of the wave. `reboot_required` tells you the kernel
   is installed-but-not-running; it says nothing about whether every BPF
   consumer of this kernel has been released against it. A probe that
   crash-loops is a fail-restart-fail loop whose systemd restarts keep the unit
   "activating" between crashes — `systemctl is-active` flapping between
   `failed` and `activating` on the same unit is this exact failure shape.

The wave itself has its own computed order: `plan_host_maintenance` (see
*Planning it, instead of reading this under pressure*, above).

### Step 4 — reboot and verify the boot, do not assume it

```bash
systemctl reboot
# then, once back:
uname -r                                          # confirm the NEW kernel
systemctl list-units --state=failed --no-legend   # expect EMPTY
nft list ruleset | wc -l                          # non-trivial; a failed
                                                  # nftables means no firewall
zpool status -x                                   # "all pools are healthy"
patronictl -c /etc/patroni/patroni.yml list       # replica back to streaming
fusebox-ctl list                                  # VMs re-adopted
```

### Step 5 — expect pinned-VM config loss

A pinned VM's rootfs is recreated on start, so config and certs written into it
do not survive (B-818). Re-run its config play afterwards. Check the
`ManagedService` row's `recovery` field, which names the exact play.

## Escalation

If the host does not come back, or `zpool status` is anything but healthy, treat
it as hardware: open a the hosting provider ticket with the console log and follow
[`server-rebuild.md`](server-rebuild.md). The fleet runs correctly on the
surviving serving host meanwhile — both hosts carry every project and DNS
round-robins — so this is a degradation, not an outage.

If this alert is firing for **every** host at once, that is expected on first
graduation and is the finding, not a bug: it means the fleet has been
accumulating un-activated updates. Roll them one at a time, leader last.
