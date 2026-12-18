# Health Signal Stale

**Symptom:** For project `<slug>` (non-paused, `:http`-strategy), the latest
in-VM `HealthCheck.checked_at` is older than 15 minutes — `HealthChecker` has
**stopped updating** this project's `/health` status. Notify-tier: the app may be
fine; what's broken is our *visibility* into it.

This is the monitor-the-monitor guard for `app-health-critical.md` (B-247). That
page fires only on a *fresh* `:critical` (deliberately, so a stale check can't pin
a page forever — the 2026-05-27 B-147 incident, where a frozen `HealthChecker`
left a two-week-old `:critical` pinned). The flip side: if the checker freezes
*during* a real outage, the page would silently resolve. This rule surfaces that
blind window instead of guessing.

## Likely causes

1. **HealthChecker Oban job is frozen / crashing** — the B-147 class. It reads
   `ReplicaState`; if that read throws or the job's queue is wedged, it stops
   upserting `health_checks`.
2. **The project has had no probeable replica for >15 min** — no `ReplicaState`
   row with a fresh `last_heartbeat_at` + `observed_ip`, so `check_project` had
   nothing to probe and stopped upserting (itself suspicious — where did the VMs go?).

## Diagnostic commands

```bash
# 1. Is the HealthChecker job running at all? (recent successful runs)
#    Check oban_jobs for worker 'OpsCenter.Jobs.HealthChecker' — state, completed_at.
#    If it's retryable/discarded or absent, the job is wedged.

# 2. How stale is every project's health check? (is this one project or all?)
#    All projects stale → HealthChecker is frozen (B-147).
#    One project stale → that project lost its probeable replicas — check /drift.

# 3. Do the project's replicas still exist with a fresh heartbeat?
ssh -p 22 root@<host> "fusebox-ctl list | grep <slug>"
```

## Recovery

- **Frozen job:** inspect the last HealthChecker error; if the job is stuck,
  it self-heals on the next tick once the underlying read recovers (max_attempts
  1, runs every 60s). If a poison state, cancel/retry the Oban job. Confirm
  `health_checks.checked_at` starts advancing again.
- **No probeable replica:** the real problem is the missing VMs, not the checker
  — triage as a down project (see `app-health-critical.md` / `all-replicas-down.md`).

## Notes

- A brand-new project that has **never** been probed does not fire this (we can't
  call "never" "went stale"). It will start being covered once it heartbeats.
