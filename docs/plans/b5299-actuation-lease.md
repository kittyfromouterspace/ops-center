# B-5299: no DB transaction across a host RPC in the reconciler

## Problem

`Reconciler.Dispatch.do_dispatch/3` takes a transaction-scoped advisory lock
(`pg_try_advisory_xact_lock`) per placement and calls the actuator — a Fusebox
RPC — inside that transaction. The transaction's timeout is 180 s; the RPCs it
wraps are allowed 300 s (`apply_config`, `apply_version`). Any host operation
slower than 3 minutes therefore:

1. loses its DB connection at 180 s (`checked out the connection for longer
   than 180000ms`), while the host keeps working;
2. fails at 300 s with `:timeout` and `actuator transaction failed: :rollback`;
3. records no outcome on that path, so the B-731 backoff never sees it and the
   serial `Reconciler.Loop` retries it first on its next pass.

On a rollout this starved fusebox's `apply_version` for about 8 minutes while
another project's slow `apply_config` kept failing (2026-12-23 and
2026-12-24). Raising the transaction timeout is not a fix: Postgres reaps idle
transactions after 5 minutes (B-108), and a pooled connection should not be
held for the length of a VM restart anyway.

## Change

1. **A row lease instead of the transaction lock.** New table
   `actuation_leases (lock_key PK, holder, action, acquired_at, expires_at)`.
   Acquire is one committed `INSERT … ON CONFLICT DO UPDATE … WHERE expires_at
   < $now RETURNING holder` (the B-1582 pattern of `Maintenance.Dispatcher`);
   release is a holder-scoped `DELETE`. The actuator runs with no transaction
   open. TTL: the longest actuator RPC (300 s) plus a margin, so a node that
   dies mid-RPC releases the placement on its own. The contract stays: a held
   lease returns `{:not_attempted, :advisory_lock_held}`; `lock_key/1` is
   unchanged.
2. **Every failure is recorded.** A lease error (DB unavailable) is a failed
   outcome that goes through `SwapBook.record_outcome/4`, like the other
   failure branches.
3. **A timeout backs off at once.** In `Reconciler.Loop`, an identical failure
   whose error is an actuator `:timeout` engages the B-731 backoff after the
   first occurrence instead of the third: each one already cost the whole
   serial loop the full RPC budget.

The host side (Fusebox `LockManager` force-releasing `{:control_plane, slug}`
after 120 s mid-apply) is a separate PR in ops-center-host under the same
ticket.

## Tests first

- `dispatch_test.exs`: the actuator runs with no transaction open
  (`Repo.in_transaction?/0` false inside a stub actuator); a live lease held by
  another holder → `{:not_attempted, :advisory_lock_held}` and the actuator is
  not called; an expired lease is taken over; the lease is released after
  success, failure and a raise; release never deletes another holder's lease.
- Loop backoff: one `:timeout` failure engages the backoff; other errors still
  need three.

## Decisions during the build

- **A dedicated `actuation_leases` table**, not rows in `maintenance_leases`:
  the reboot wave reads `maintenance_leases` for its fleet fence, and mixing
  per-placement actuation rows into it would couple two unrelated fences. The
  migration is additive (new table only).
- **Lease TTL 600 s.** apply_config and apply_version are 300 s RPCs, preceded
  by a boot-token push (15 s) and artifact checks. The TTL only matters when a
  holder dies mid-RPC; it must never expire under a live one, which would let a
  second instance in mid-restart.
- **The lease timestamps are compared to a parameter, not `now()`**, so the
  comparison never depends on the session time zone.
- **`{:failed, "lease: …"}` keeps the old `{:failed, "txn: …"}` shape**, which
  Loop and ShadowRun already handle, and it now goes through
  `SwapBook.record_outcome/4`.
- **Timeout backoff after one failure.** The test shows two rows over ten ticks,
  not one: the first dispatch opens the SwapAttempt (B-111), so the second
  tick's decision carries `swap_phase` and is a new backoff key. A hard error
  still needs three identical failures per key.
