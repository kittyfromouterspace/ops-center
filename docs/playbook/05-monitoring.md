# 05 — Monitoring, Alerts, SLOs

The full design lives in `docs/alert-driven-monitoring-proposal.md` (status: shipped, see §12). This file is the *agent-facing* contract: what's already true, what's forbidden, and how to add a new signal without making the system noisier.

The premise, from the proposal §1:

> Every page must correspond to a user-visible symptom that requires a human to do something the reconciler will not do for them. Everything else is a dashboard row.

---

## M1. Three tiers, used as intended

| Tier | Destination | When |
|---|---|---|
| **page** | Admin Discord `@ops` + `#alerts` thread | User-visible outage; immediate human required |
| **notify** | Per-project Discord `#monitoring` thread, no `@` | Operational issue, no user impact, human should look soon |
| **dashboard** | `/drift`, project page, alert log | Drift, transient issues, anything self-correcting |

**Hard rules:**
- A page must correspond to a user-visible symptom. CPU 90% is **not** page-worthy; "all replicas of project X are down for 2 minutes" is.
- A notify must require a human action that isn't urgent.
- Everything else is dashboard. The dashboard is rich; the phone is silent.

---

## M2. Alert taxonomy (the seven page-worthy rules)

Source: alert-driven-monitoring-proposal.md §2. All shipped.

| # | Rule module | Symptom | Required action |
|---|---|---|---|
| 1 | `AllReplicasDown` | Domain returns 5xx/timeout for users | Investigate VM, env, DB |
| 2 | `ConvergenceStuck` | New deploy never goes live (>10m) | Inspect `swap_phase`, `last_swap_error` |
| 3 | `ReconcilerSilent` | Control plane itself dead (≥3m) | Restart OpsCenter, check leader |
| 4 | `FuseboxPeerUnreachable` | One server cannot deploy/heartbeat | Restore wg0 / Fusebox |
| 5 | `HAProxyDown` | Public HTTPS probe fails | Check HAProxy, services.d, certs |
| 6 | `PatroniLeaderAbsent` | Writes about to fail | Patroni runbook |
| 7 | `DiskHigh` | >95% on a host | Free space / GC |
| 8 | `HostCriticalEvent` | Falco CRITICAL event (privilege escalation, kernel module load, eBPF abuse) | Investigate host immediately; check `/var/log/auth.log`, running processes, Falco timeline |
| 9 | `HostUnexpectedProcess` | Process outside whitelist on host | Check if legitimate; update `host_allowed_binaries` in Ansible if so |
| 10 | `HostUnexpectedOutbound` | Unexpected outbound connection from host | Identify destination; check if new legitimate dependency |
| 11 | `HostFileIntegrityDrift` | Critical file changed on host (`/etc`, `/opt`, `/usr/local`) | Verify change was Ansible-driven; if not, investigate |
| 12 | `HostConfigDrift` | On-disk config diverges from Ansible-declared reference | Run Ansible playbook to reconcile; investigate if unexpected |
| 13 | `SshBruteForce` | Rapid failed SSH auth (≥10 failures/IP in 5min) | Check `fail2ban` status; identify source IP; block if external |
| 14 | `HostNewListener` | Unexpected listening socket on host | Identify process; validate against expected listeners (manifest §S10) |
| 15 | `FalcoSilent` | No Falco events received for ≥5min | Check `systemctl status falco`; check Fusebox `/falco/events` endpoint |

**Forbidden:**
- A new page-tier rule without a runbook at `infrastructure/runbooks/<slug>.md`.
- A page on a single replica (DNS RR absorbs it; the user sees no error).
- A page on `ReconcilerDecision != :converged` — that IS the system working.
- A page on any retry that hasn't exhausted (`BuildQueue :building` → reaped by `StaleBuildReaper`).

---

## M3. SLI / SLO baseline

Six SLIs, each grounded in existing telemetry:

| SLI | What | Source |
|---|---|---|
| A | Public availability per domain | `[:ops_center, :probe, :https_result]` |
| B | Replica health per (project, server) | `[:ops_center, :health_check, :checked]` |
| C | Deploy latency per push | `[:ops_center, :reconciler, :decided]` + `BuildQueue` rows |
| D | Reconciler liveness | `[:ops_center, :reconciler, :decided]` event presence |
| E | DB write availability | `[:ops_center, :database, :replication_lag]` |
| F | Backup recency (RPO) | `BackupManifest.completed_at` |
| G | Host security posture | `[:ops_center, :security, :event]` (Falco + PeriodicScanner events) |

**SLO targets (30-day rolling):**

| SLI | SLO | Budget |
|---|---|---|
| A | 99.5% | 3h 36m |
| B | 99.0% | 7h 12m |
| C | 95% converge ≤12min | 5% may exceed |
| D | 99.5% | 3h 36m |
| E | 99.9% | 43m |
| F | 100% days have a backup ≤26h | 0 misses |
| G | 100% CRITICAL events paged within 60s | Missed page = incident |

**Hard rules:**
- A new SLI requires a target, a source, and a window. Bare "let's track X" is not an SLI.
- New SLIs ship in shadow for 30 days before their burn-rate alerts go authoritative.
- Aspirational 99.99% is forbidden — our DNS-RR-on-two-the hosting provider-boxes architecture cannot deliver it.

---

## M4. Burn-rate, not threshold

Burn-rate alerts (from proposal §8.3):

| Burn rate | Short / Long window | Tier |
|---|---|---|
| 14.4× | 5min / 1h | page |
| 6× | 30min / 6h | page |
| 3× | 2h / 24h | notify |
| 1× | 24h / 72h | dashboard / weekly report |

**Hard rule:** the two short windows BOTH must be burning before a page fires (the multi-window guard against single-bucket flap).

---

## M5. Runbook coupling

**Enforced at boot** (`OpsCenter.Monitoring.Registry.validate!/0`):
- Every paging rule MUST declare `runbook_path/0`.
- The file at `infrastructure/runbooks/<runbook_path>` MUST exist.
- Pre-commit `mix opscenter.lint_runbooks` enforces the structure:
  1. **Symptom** (one line, matches the paging subject)
  2. **Likely Causes** (bulleted, by frequency)
  3. **Diagnostic Commands** (copy-pasteable, prefer `fusebox-ctl` over raw SSH)
  4. **Remediation** (least destructive first)
  5. **Escalation** (who/what when remediation fails)

A missing or malformed runbook fails the application start in `:test`/`:dev` and emits a `:critical` log in `:prod`.

---

## M6. Alert payload contract

Every page renders the operator-friendly form (proposal §9.1):

```
[PAGE] <SLI> burn <rate>× — <project> (<server>)
SLO: <target> / <window>   budget left: <minutes> at current burn
Symptom: <one-line>
Last 3 decisions (<server>):
  T-90s  <decision> target=<hash> → <outcome>
  T-45s  <decision> target=<hash> → <outcome>
  T-15s  <decision> target=<hash> → <outcome>
swap_phase: <phase>   last_swap_error: <error>
Hint: <rule-supplied remediation_hint>
Runbook: https://ops-center.example.com/runbooks/<slug>
Drift:   https://ops-center.example.com/drift?project=<slug>
Ack:     https://ops-center.example.com/alerts/<id>/ack
```

**Required fields (first-class on `Alert`):**
- `rule_module`, `scope_key`, `slo_id`, `runbook_path`
- `ack_by_user_id`, `ack_until`, `suppressed_until`

**Inside `metadata`:**
- `recent_decisions` (last 3 `ReconcilerDecision` rows)
- `burn_rate`, `budget_remaining_minutes`
- `remediation_hint`

---

## M7. Acknowledge + suppress

Three Ash actions on `Alert`:
- `:acknowledge` — sets `ack_until = now + 30m`. Renotification suppressed while now < ack_until.
- `:extend_ack` — bumps `ack_until`; logs `:ack_extended` notification.
- `:suppress_rule` — writes to `AlertSuppression` (one row per suppression, never mutated). Filters new alerts.

**Caps:** non-admin = 4h, admin = 24h, `mix` task = 7d with written justification.

**Forbidden:**
- Suppressing without a reason.
- Suppression > 7d.
- "Silence it later" silences that become permanent — the expiring suppression emits a notify-tier message 10min before lapsing.

### Notify grace (the owner gets first go)

A firing is on the board from its first tick, but it only **notifies** once it has outlived its grace (`Monitoring.notify_grace_seconds/2`). If the owner fixes it first, nobody is messaged, and no recovery is sent either. This is not a mute: a firing that outlives the grace notifies exactly as before.

| Case | Grace |
|---|---|
| Remediation owner `:converger` | 5 min (`config :ops_center, OpsCenter.Monitoring, self_heal_grace_minutes:`) |
| Rule declares `notify_grace_seconds/0` | that value (`RuleEvaluateTimeout` 5 min, `HostVulnerable` 3 h for the agent's patch loop) |
| Host alert within 10 min of an executed `apply_host_updates` / `restart_host_unit` / `reboot_host` on that host | 5 min, critical included |
| `:critical` severity (otherwise) | none, notifies at once |

Measured 2026-10-07..21: 69 of 175 alerts were converger-owned and healed themselves, and 25 of 30 `host_vulnerable` alerts were patched by the agent within 2 h. Every one of them still sent a message.

---

## M8. Incident lifecycle

When `Alert.resolve` fires, `IncidentDraftWorker` auto-assembles a post-mortem from existing data:
- `AlertNotification` rows → timeline
- `ReconcilerDecision` rows in `[opened_at, resolved_at]` → what the system tried
- Fusebox swap_phase transitions → actuator outcomes
- `PeerHealth` snapshots → flap log
- `desired_config_hash` diff at open vs resolve

The draft lands in `Incident.draft_markdown` on a row in the `:draft` state. Episodes group into **series** by `series_key` (`<rule_module>|<scope_key>`): once a series has an anchor (a published write-up or a human dismissal), later episodes are recorded as recurrences — a timeline line and a counter on the anchor, never a new draft. The `/incidents` queue is one row per series, worst-first.

A human reviews at `/incidents/:id` and publishes with the **Publish** button. Publishing writes to the **database** (the anchor; siblings are superseded, `published_at` is stamped), not to a file — `docs/incidents/*.md` is the intended cold archive, but no exporter exists yet, so the database row is currently the only copy. The incident reviewer agent (`scribe`) may also author the write-up: it records a **shadow review** on the draft (`publish: false`, a human publishes) until the Gate B quality bar is met, then publishes directly with `reviewed_by_kind: :agent`; every agent publish is reversible (Unpublish). A shadow `no_incident` is a *pending* dismissal a human confirms. A published write-up is ingested into fleet memory live.

**Hard rule:** the weekly noise report (Mondays 09:00) includes "Unreviewed incidents (N)". Friction goes from "write a doc" to "read and edit a doc."

---

## M9. Telemetry instrumentation

Every collector job emits via `:telemetry.execute/3`. The handler (`Monitoring.TelemetryHandler`) demuxes to `SliWindow` (ETS) + `AlertManager`.

**Existing event surfaces:**
- `[:ops_center, :metrics, :collected]` from the `HeartbeatController` (host CPU/mem/disk off the fusebox heartbeat; B-170 — was `MetricsCollector`)
- `[:ops_center, :health_check, :checked]` from `HealthChecker`
- `[:ops_center, :reconciler, :decided]` from `ReconcilerShadowRun`
- `[:ops_center, :database, :replication_lag]` from `DatabaseMonitor`
- `[:ops_center, :probe, :https_result]` from `PublicEndpointProbe`
- `[:ops_center, :security, :event]` from `SecurityEventHandler` (Falco + PeriodicScanner events)

**Cross-repo (proposal §10):**
- Fusebox: `[:fusebox, :vm, :start|:stop]`, `[:fusebox, :deploy, :step]`, `[:fusebox, :host, :resources]`, `[:fusebox, :rpc, :call]`, `[:fusebox, :security, :scan_complete]`, `[:fusebox, :security, :event_buffer_flush]`, `[:fusebox, :mnesia, :cluster_health]`
- BuildAgent: `[:build_agent, :build, :step]`, `[:build_agent, :deploy, :step]`, `[:build_agent, :host_daemon, :request]`, `[:build_agent, :artifact, :copy]`

Cross-repo emission is wired on the OpsCenter side via `POST /api/internal/telemetry`. Sibling repos need their own instrumentation PRs.

**Forbidden:**
- Adding a telemetry event without a consumer.
- A consumer that doesn't reach `SliWindow` or `AlertManager`.

---

## M10. Multi-server coordination

`AlertManager` is a **singleton** elected via `:global.register_name/2` (proposal §11.3). Standby promotes within libcluster's polling interval (~15s).

**Hard rules:**
- Never run `AlertManager` on both nodes simultaneously.
- `SliWindow` is in-memory ETS; rehydrate from `SloMeasurement` on promotion.
- Cross-node PubSub via `Phoenix.PubSub.PG2` (default) propagates telemetry to both nodes.

**Failure modes (and how the design handles them):**
- Both lose PubSub but keep Postgres → leader still evaluates from Postgres.
- Both lose Postgres → `ReconcilerSilent` fires (it's the canary for "we can't observe anything").
- Partition → `:global` reconciles on heal; `Alert.upsert_for_service` is idempotent so a brief double-write is harmless.

---

## M11. Anti-patterns (refuse on review)

- **Alert on `ReconcilerDecision != :converged`.** Convergence in flight is the system working.
- **Alert on log line patterns.** Grep-the-logs is fragile. If a log line matters, the code that wrote it should also emit a typed event.
- **Alert on retries that haven't exhausted.** Backups, build queue claims, RPC retries — wait for terminal failure.
- **Alert per-replica when the project has redundancy.** The user-visible symptom is "all replicas down."
- **A rule without a runbook.** No exceptions.
- **Bypass the cooldown.** Renotification more often than the cooldown means we tuned the wrong threshold.
- **Let the reconciler page itself for things it's about to fix.** The 10-min window in alert 2 is deliberately longer than the worst-case phased swap.
- **Recovery messages louder than the original.** Recovery uses normal formatting + `[OK]` prefix; suppressed entirely if `resolved_at - first_failed_at < 60s` (false positive flow into the noise report instead).

---

## M12. Adding a new alert rule

1. **Decide the tier.** Is this user-visible? Page. Operator-only? Notify. Self-correcting? Dashboard.
2. **Decide the source.** Is this derivable from an existing SLI? Use a burn-rate rule. Brand new? Add the telemetry event first.
3. **Write the runbook.** `infrastructure/runbooks/<slug>.md` with the 5-section structure. Pre-commit linter will refuse otherwise.
4. **Implement the rule.**
   ```elixir
   defmodule OpsCenter.Monitoring.Rules.MyNewRule do
     use OpsCenter.Monitoring.Rule

     @impl true
     def evaluate(ctx), do: [...]

     @impl true
     def runbook_path, do: "my-new-rule.md"

     @impl true
     def shadow_until, do: ~U[2026-06-23 00:00:00Z]  # 30 days from ship
   end
   ```
5. **Register in `OpsCenter.Monitoring.Registry`.** Boot validation runs.
6. **Ship in shadow.** Watch for a week.
7. **Flip to authoritative.** Drop `shadow_until` or set to past.

---

## M13. Weekly noise report

`OpsCenter.Jobs.WeeklyNoiseReport` runs Mondays at 09:00 UTC. Posts to admin Discord `#monitoring`:
- Top 5 firing rules by count
- Top 5 fastest auto-resolves (potential false positives)
- 30-day attainment for every SLI
- Unreviewed incidents (count)
- Maintenance windows that sat in maintenance > 10% of the week (likely chronic problems)
- Rules that fired ≥3× during in-flight deploy windows (likely threshold-too-tight)

If the noise report flags a rule as noisy and it's not actionable, **the rule is wrong**, not the noise.

---

## Reading the LiveViews

| Page | Purpose |
|---|---|
| `/drift` | Per-project per-replica desired vs observed |
| `/monitoring` | Active alerts + ack/extend/silence controls |
| `/slo-attainment` | Per-SLI 30-day attainment, budget remaining, scope breakdown |
| `/incidents` | List of post-incident drafts |
| `/incidents/:id` | Review/edit/publish a single incident |
| `/security` | Security event timeline, FIM baseline, process whitelist, SSH auth log viewer |
| `/runbooks/:slug` | Raw markdown of a runbook (linked from every page) |
