# Host Silent

**Symptom:** A bare-metal host has stopped reporting on both host-daemon channels (`host_facts` and the fusebox heartbeat) for more than 10 minutes, while its guest VMs may still be serving traffic.

This is the "the box is a zombie" alert. It is deliberately NOT the same as
"the site is down" — read the first line of Remediation before you touch
anything, because the usual instinct (restart a service) does not apply.

## Likely Causes

Ordered by what 2026-09-03 and its predecessors actually were.

1. **Host-level I/O pile-up.** Something inside a VM saturated (or hung) the
   host's storage; every host process that touches disk blocks in uninterruptible
   `D` state and never returns. The host keeps forwarding packets and its
   already-running Firecracker VMs keep answering HTTP, so external probes look
   fine — but nothing that needs a *new* process or a *new* connection works.
   **Signature: load average climbing without bound while `cpu%` FALLS.** This is
   the 2026-09-03 server4 outage (load 23 → 351 over two hours at 12% CPU,
   triggered by a 991-job example_app bulk-download burst on the ingest VM).
2. **Host OOM / swap thrash.** Similar shape, but memory% is pinned and
   `VmOomKilled` usually fires alongside. Distinguish from cause 1 by whether
   memory% moved at all — in an I/O pile-up it stays flat.
3. **Hung or failing storage device.** Same symptom as cause 1 with no workload
   to explain it. A monotone load climb that never plateaus points here rather
   than at saturation; a saturated-but-working disk reaches an equilibrium.
4. **Kernel panic / hard lockup.** The host stops forwarding packets too, so
   this one also breaks ICMP and the public HTTPS probe. Rare.
5. **Both pumps genuinely broken while the host is fine.** Possible but
   unlikely — it requires two independent failures. Verify before assuming it,
   because assuming it is how a dead host stays dead for three hours.

## Diagnostic Commands

Run these from a healthy peer. Answer them **in order** — the point is to
separate "the host is gone" from "the host is wedged", because the second one
still answers some probes.

```bash
# 1. Does the kernel still respond? (packets forward long after userspace dies)
ping -c3 10.80.<N>.1

# 2. Can you get a shell? A host that refuses EVERY source — including peers on
#    the WireGuard mesh — with "Not allowed at this time" or an instant reset is
#    NOT a network or key problem. That message is sshd dropping connections
#    because MaxStartups is saturated: session forks are hanging and piling up.
#    Deterministic refusal from every source == userspace cannot fork.
ssh -p 22 root@10.80.<N>.1 hostname

# 3. Read the last telemetry BEFORE it went quiet. This is the money query:
#    load climbing + cpu% falling + memory flat + disk flat = I/O pile-up.
#    Run on the Patroni leader.
sudo -u postgres psql -d ops_center -c "
  SELECT date_trunc('minute', recorded_at) AS t,
         max(value) FILTER (WHERE metric_type='load' AND labels->>'window'='1') AS load1,
         avg(value) FILTER (WHERE metric_type='cpu')    AS cpu_pct,
         avg(value) FILTER (WHERE metric_type='memory') AS mem_pct,
         avg(value) FILTER (WHERE metric_type='disk')   AS disk_pct
    FROM metrics
   WHERE server_id = (SELECT id FROM servers WHERE name='<server>')
     AND recorded_at > now() - interval '6 hours'
   GROUP BY 1 ORDER BY 1;"

# 4. How long has each channel been quiet, and which died FIRST? An ordering of
#    host_facts-then-heartbeat means progressive userspace death, not a crash.
sudo -u postgres psql -d ops_center -c "
  SELECT server_name, collected_at, now() - collected_at AS facts_age
    FROM host_facts ORDER BY server_name;"

# 5. Are the guest VMs still serving? (they usually are — do not let this
#    reassure you) Both are checked because HAProxy round-robins across hosts,
#    so a wedged host degrades requests entering via EITHER public IP.
curl -s -o /dev/null -w '%{http_code} %{time_total}s\n' \
  --resolve <domain>:443:<host-public-ip> https://<domain>/

# 6. Is the host's PostgreSQL replica still streaming? A wedged host drops its
#    walreceiver and the slot goes inactive while WAL accumulates on the leader.
sudo -u postgres psql -d postgres -c "
  SELECT slot_name, active,
         pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS behind
    FROM pg_replication_slots;"

# 7. Fusebox cluster view from the peer
fusebox-ctl list
journalctl -t fusebox --since -30min | grep -i 'unable to connect'
```

## Remediation

**Least destructive first. Note that for cause 1 and 3 the least destructive
option that actually works is a reset — a wedged host does not recover on its
own, and every minute spent trying to be gentle is a minute of degraded
service.** Confirm with the operator before resetting; it is externally visible.

### Step 0 — stop the bleeding for users (do this first)

While the host is wedged, HAProxy on **both** hosts still round-robins into its
backends, so roughly half of all requests hit starved VMs regardless of which
public IP the client resolved. Recovering the host is what fixes this; there is
no useful partial mitigation short of that.

### Step 1 — quiesce whatever caused it, BEFORE the host comes back

If cause 1 (a workload burst), the queue that saturated the host is still there
and will resume the moment the box boots. Two levers, both first-class:

```bash
# a) Stop the reconciler churning against the dead host (it retries every ~30s
#    and every attempt fails :node_unreachable).
#    Set ProjectIntent.paused = true for the offending project.
#
# b) Make the host's VMs come back IDLE. Server.status = :draining is reflected
#    in the heartbeat response as `drain: true`, and each guest self-drains its
#    heavy Oban queues (B-628/B-639).
#
# Run inside the ops_center VM, via the Ash actions — never raw SQL, or the
# after-action broadcast does not fire:
fusebox-ctl ssh <ops-center-vm> "/opt/app/bin/ops_center rpc '...'"
```

`paused` alone does **not** stop Oban — it stops reconciliation. `:draining` is
the lever that quiesces queues. Use both.

### Step 2 — reset the host

There is no remote fix for a host whose userspace cannot fork. Use the hosting provider
Robot console. **Read the console/serial log before resetting** if you can:
`nvme`, `zio`, `deadman` or `blocked for more than 120 seconds` messages
distinguish cause 3 (hardware, plan a rebuild) from cause 1 (workload, tune the
concurrency). Once you reset, that evidence is gone.

### Step 3 — verify the boot, do not assume it

A recovery reboot is when latent boot-order bugs surface. Check explicitly:

```bash
systemctl list-units --state=failed --no-legend   # expect EMPTY
systemctl is-active fusebox haproxy patroni pgbouncer meilisearch nftables
nft list ruleset | wc -l                          # a failed nftables = no
                                                  # firewall AND no masquerade
zpool status -x                                   # expect "all pools are healthy"
patronictl -c /etc/patroni/patroni.yml list       # replica back to streaming, lag 0
```

On 2026-09-03 server4 booted with `nftables.service` failed — no firewall, no
NAT, no cross-server VM forwarding — while everything else looked healthy. The
cause was `iif`/`oif` rules resolving an interface index at ruleset-load time
for interfaces that do not exist that early in boot (fixed in the `nftables`
role: everything except `lo` and the WAN interface now uses `iifname`/`oifname`).

### Step 4 — restore the levers from step 1

Once the host is stable and its VMs have converged, set `Server.status` back to
`:online` and un-pause the project. **Do not skip this** — a host left
`:draining` keeps its guests' heavy queues parked indefinitely, which looks
exactly like a silently broken pipeline a week later.

## Escalation

If the host does not come back after a reset, or `zpool status` reports anything
other than healthy, treat it as hardware: open a the hosting provider ticket with the console
log and follow `server-rebuild.md`. The fleet runs correctly on the surviving
serving host in the meantime (DNS round-robins, and both hosts carry every
project), so this is a degradation and not an outage — do not rush a rebuild
into a half-understood disk fault.

If the same host goes silent twice for the same workload reason, the fix is not
operational, it is a bound on that workload's concurrency: see `R17` in
[`docs/playbook/01-hard-rules.md`](../../docs/playbook/01-hard-rules.md), which
is the CPU-side statement of the same physics.
