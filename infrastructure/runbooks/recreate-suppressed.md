# recreate_suppressed — the app-dead self-heal is being refused on a host

**Alert type:** `:recreate_suppressed` · **Rule:** `OpsCenter.Monitoring.Rules.RecreateSuppressed` · **Ticket:** B-978

## What it means

The reconciler decided one or more VMs on a host were app-dead, and then
**declined to recreate them**. It declined for one of two reasons, both
introduced by B-978:

| Decision on /drift | Meaning |
|---|---|
| `:await_reporting_path` | That host's `be_ops_center` backend has **zero healthy servers**. Every app on the host reports its liveness through that backend, so an absent heartbeat is `:unknown`, not `:dead`. Manifest §1.6 forbids acting on `:unknown`. |

> **Scope of the reporting-path gate.** It fires only on a *positive* read — HAProxy answered and the backend has no UP server. If the socket is unreadable or the host runs no HAProxy at all (**server6 and server7 do not**), the gate fails **open**, matching every other B-359 HAProxy-truth gate. Those hosts have no local edge for their liveness to travel through, so the coupling does not exist there; the per-host breaker, which reads no HAProxy, is their bound.
| `:await_recreate_breaker` | More recreates were dispatched on this host inside the window (default 3 in 600 s) than any real fault produces. The breaker opened. **VMs were already stopped before it did.** |
| `:await_app_attested` (B-982) | The guest's heartbeat is stale, but **fusebox probed the VM directly on the fc-bridge and the app answered**. This is not an inference — the app is serving, so what is broken is the path its heartbeat travels. Works on every host class (it reads no HAProxy), so on server6/server7 it is the only one of the three that can fire. |

> **`:await_app_attested` is the most diagnostic of the three.** The other two say "I cannot judge". This one says "I asked and it is alive." If you see it, the app is fine and the *reporting path* is the fault: check `be_ops_center` on that host, then the guest's `/etc/hosts` pin (`ops-center.example.com` → the fc-bridge gateway) and the `ops_center_tls` frontend on `172.20.<N>.1:443`. The reading is per-VM and is refreshed roughly every 30 s; it stops counting after 180 s without a refresh, so a hold that persists is a live, ongoing condition, not a stuck flag.

All three refusals are correct. None is a resolution — while a hold is engaged,
**app-dead recovery is off for that host**, so a genuinely dead VM there will
not self-heal until you clear the underlying fault.

Severity is `:critical` when the breaker was involved (VMs were stopped),
`:warning` when only the reporting-path hold fired (nothing was stopped).

## Why this exists

`recreate_app_dead` (B-337) could not tell "the app is dead" from "I cannot hear
the app". fusebox posts telemetry and heartbeats through its **own host's**
HAProxy, so a single dead `be_ops_center` backend silences every application on
that host at once — and the control plane read that silence as death:

* **2026-06-25** — deriver reload churn emptied the edge; exampleapp web looped.
* **2026-06-29** — a co-located peer deploy's churn; ops_center/server5 flapped ~8 min.
* **2026-08-07** — `swap_wait_haproxy` certified a converge it never ran, the
  reaper trusted it, and server5's edge was dead for 17 minutes. **All six
  projects on the host were stopped in twenty seconds.** All six were healthy.
  `coding_agent` (server5-only) was recreated four times and was genuinely down
  ~4 min.

## Diagnosis

**1. Read HAProxy's runtime, not the config file.** `haproxy.cfg` on disk is not
the live source of truth (it cost a wrong conclusion during the 2026-08-07
investigation).

```bash
# From an ops_center node / MCP:
haproxy_backends            # per (server, backend, server-line) UP/DOWN

# On the host, if you need the raw view (socat is NOT installed; use nc -U):
ssh -p 22 root@<host> "echo 'show servers state be_ops_center' | nc -U /run/haproxy/admin.sock"
```

Zero UP lines in `be_ops_center` on that host confirms the reporting-path hold is
right and tells you the fault is at the edge, not in the apps.

**2. Check whether the backend points at a live address.** The 2026-08-07 shape
was a backend left pointing at a **reaped** VM after a swap gate passed without
doing its work (B-977).

```bash
running_vms                 # what is actually up on the host
deployment_status <slug>    # what the control plane believes
```

**3. Check the holds themselves.** `/drift` shows the decision atoms; the
alert metadata carries `holds`, `projects_affected`, `breaker_open`,
`reporting_path_down`.

**4. Rule out a genuine host-level failure.** If several apps really did die at
once (host OOM, a wedged Patroni leader, ENOSPC), the breaker is doing exactly
its job — it converted a storm into this page. Check `host_facts`, `free`,
`vmstat` run-queue (>16 = real saturation; `/proc/loadavg` is misleading), and
the zpool.

## Resolution

* **Edge pointing at a dead/reaped VM** → make the backend converge. Force the
  `haproxy_converge` for that (project, server) via the reconciler, or check
  `HAProxyDeriver` is running and its reload took. The holds self-clear on the
  next tick once a backend is UP, and normal app-dead recovery resumes on its
  own.
* **Breaker opened on a genuine multi-app host failure** → fix the host cause.
  The breaker's window rolls, so it re-closes by itself once the burst ages out;
  there is nothing to reset.
* **Never** "clear" this by stopping VMs by hand to make the alert go away. The
  whole point of the hold is that the liveness readings driving those stops are
  not trustworthy.

## Escape hatches (runtime, no deploy)

Both gates are runtime flags. Use them only with a reason — turning them off
restores the exact behaviour that caused three incidents.

```elixir
config :ops_center, :recreate_reporting_path_gate, false   # disable the :unknown gate
config :ops_center, :recreate_breaker, false               # disable the per-host breaker
config :ops_center, :recreate_breaker_max, 3               # recreates per host per window
config :ops_center, :recreate_breaker_window_seconds, 600
config :ops_center, :recreate_app_probe_gate, false        # B-982: ignore the host's attestation
config :ops_center, :app_probe_max_age_seconds, 180        # how old an attestation may be
```

The B-982 attestation can also be switched off at the source, on one host, with
no ops_center change at all — useful if a single host's prober is suspect:

```elixir
# in the fusebox release's config, or via a remote console on that host:
config :fusebox, Fusebox.AppLivenessProbe, enabled: false
```

fusebox then stops sending the field, ops_center's stored copy ages past
`app_probe_max_age_seconds`, and that host reverts to pre-B-982 behaviour on its
own within ~3 minutes. **This is also what happens automatically if the prober
crashes or is wedged** — the veto expires rather than persisting, which is why a
broken prober cannot pin a dead app alive.

The whole self-heal can also be stopped outright with
`config :ops_center, :app_dead_recreate_mode, :shadow` (B-654).

## Related

* B-982 — the host-side liveness attestation (`Fusebox.AppLivenessProbe`) that removes the coupling B-978 bounded.
* B-977 — `swap_wait_haproxy` must verify, not assert. The initiating fault on 2026-08-07.
* B-337 — the `recreate_app_dead` self-heal itself.
* B-359 — heartbeat is not HAProxy truth.
* `docs/incidents/2026-08-07-ops-center-self-deploy-haproxy-gate-lie-server5-recreate-storm.md`
* `docs/incidents/2026-06-29-ops-center-s5-recreate-app-dead-churn-storm.md`
* `docs/incidents/2026-06-25-exampleapp-down-fresh-boot-migrate-hang.md`
