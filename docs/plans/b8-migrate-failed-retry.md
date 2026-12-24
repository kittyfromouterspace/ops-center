# B-8: retry an in-place restart soon after a failed migrate

Since B-5146 a failed `bin/migrate` stops the start before the daemon. For a
swap that is harmless (the old VM keeps serving). For an in-place
`apply_config` it is not: the old app is stopped before migrate, so after a
failed migrate the app is down until the next attempt.

The next attempt comes late. `Dispatch` stamps `last_apply_attempted_at`
before the RPC (B-1615), and two gates then hold a re-dispatch until the app
heartbeats after that stamp:

- `Reconciler.apply_config_in_flight?/1` (decision `:bare_metal_in_flight`),
  capped at 300 s;
- `Dispatch.apply_in_flight?/1` → `Loop.apply_unconfirmed?/2` (B-2023),
  capped at 300 s.

A stopped app never heartbeats, so each attempt costs about 5 minutes of
downtime. A schema error should keep failing visibly; a transient cause (a
short DB outage, a lock timeout) should heal within a minute.

## Change

1. **Loop remembers a failed in-place restart.** When `:apply_config` fails
   with `{:migrate_failed, _}` or `{:restart_failed, _}`, the Loop records it
   per placement: `{config_hash, error, attempts, failed_at}`. The existing
   B-731 `failures` map can't hold it: the next tick decides
   `:bare_metal_in_flight`, a different decision, which clears that entry.
   The new entry clears on a successful `:apply_config`, when the desired
   config hash changes (a new target starts over), and when the placement
   converges.
2. **Short backoff.** The Loop tells the decider a retry is due once
   15 s / 30 s / 60 s have passed since the 1st / 2nd / 3rd failure
   (`apply_retry_due: true` in the evaluate ctx). Then:
   - `Reconciler` decides `:apply_config` instead of `:bare_metal_in_flight`;
   - the actuator ctx carries the flag, so `Dispatch` skips its
     duplicate-apply guard for that one dispatch.
   After the third failure the gates work as before (300 s cadence), so a
   real schema error doesn't restart the app every minute. With the Loop's
   30 s periodic tick, "15 s" means "at the next pass after 15 s".
3. **Typed alert.** A rule `ApplyMigrateFailed` fires per (project, server,
   placement) while the latest `:apply_config` decision in the last 15
   minutes failed with `migrate_failed` (or `restart_failed`). Its message
   carries the tail of the error, redacted: URL credentials
   (`scheme://user:pass@`) and `key|token|secret|password: value` pairs are
   masked before the text reaches an alert. Route: `:page` for migrate (the
   app is down), runbook `apply-migrate-failed.md`.

## Tests first

- Pure decider: config drift with an attempt in flight decides
  `:bare_metal_in_flight`, but `:apply_config` when `apply_retry_due` is set.
- Loop schedule (pure helper): due after 15/30/60 s for attempts 1–3, never
  "due" after attempt 3; a different config hash resets it; only
  migrate/restart failures count.
- Dispatch: with the flag, an in-flight apply is dispatched; without it, it
  is still skipped (B-2023 unchanged).
- Rule: a recent failed decision fires with the redacted tail; a later
  successful apply_config clears it; an old one doesn't fire; a swap
  failure doesn't fire.

## Decisions during the build

- The retry rides on the decision's `metadata` (`apply_retry: n`), which the
  actuator ctx already carries, so no Decision field or schema change is
  needed. Dispatch skips its B-2023 guard only for such a decision.
- The retry memory is per node and in memory. A peer node's Loop doesn't
  know about the failure and keeps the normal cadence, which is the safe
  side; a node restart forgets it, which only means the old 300 s wait.
- `ApplyMigrateFailed` pages (`:page`, severity critical): the placement is
  down. It isn't shipped in shadow, since the ticket asks for the operator
  to see it at once. Category `:deploy`, like RecreateSuppressed.
- The rule masks URL passwords and `key/token/secret/password: value`
  pairs before the error reaches an alert, and keeps the last 600
  characters. `reconciler_decisions.actuator_error` itself is unchanged.
- The rule's test was written together with the rule (the module didn't
  exist yet); the alert-type coverage guard was the red check for the
  wiring.
