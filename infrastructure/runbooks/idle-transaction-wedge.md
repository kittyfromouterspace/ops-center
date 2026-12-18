# Runbook — `idle_transaction_wedge`

**Rule:** `OpsCenter.Monitoring.Rules.IdleTransactionWedge` (B-849)
**Tier:** notify. Warn past 120 s open, critical at 600 s or 3+ sessions.

## What this is

A transaction on the Patroni leader has been open for minutes while its client
is not driving it, and other sessions are queueing behind whatever it holds.

The incident that produced this rule: on 2026-07-30 a `create_backlog_item`
stalled mid-transaction while the control plane was swapping, holding the
`NumberAllocator` advisory lock. **22 sessions queued behind it for 28 minutes.**
It was found only because somebody went looking in `pg_stat_activity` by hand.

## Read this before you start terminating things

**Terminating the head blocker alone does not drain the queue.** Each waiter, on
acquiring the lock, finds that its own client gave up long ago — so it
immediately goes `idle in transaction` and becomes the new head. The queue
re-wedges once per termination.

**Terminate the whole cohort in one pass.**

## Triage

1. **See the shape** (on the leader — find it with `patronictl -c /etc/patroni/patroni.yml list`):

   ```sql
   SELECT pid, datname, usename, state, wait_event_type, wait_event,
          extract(epoch from now() - xact_start)::int AS xact_age,
          left(query, 80)
   FROM pg_stat_activity
   WHERE xact_start < now() - interval '2 minutes'
     AND (state = 'idle in transaction'
          OR (state = 'active' AND wait_event_type = 'Lock'))
   ORDER BY xact_start;
   ```

2. **Confirm it is a queue, not one slow thing.** A single `idle in transaction`
   session with nothing blocked is a leak to investigate, not an outage. Several
   `active`/`Lock` rows behind one holder is the wedge.

3. **Clear the cohort in one statement:**

   ```sql
   SELECT pg_terminate_backend(pid)
   FROM pg_stat_activity
   WHERE xact_start < now() - interval '10 minutes'
     AND (state = 'idle in transaction'
          OR (state = 'active' AND wait_event_type = 'Lock'));
   ```

   Widen the interval only after reading the list — this terminates real work if
   the bound is too loose.

4. **Check what committed anyway.** A client-side timeout is not a rollback. Once
   unblocked, every queued transaction that still had a live server session
   *completes and commits*, so an operation that reported failure to its caller
   can succeed later. After the 2026-07-30 clear, one ticket existed 6 times and
   another agent's existed 5. Look for duplicates on the natural key of whatever
   was being written.

## Why `idle_in_transaction_session_timeout` does not save you

It is set cluster-wide at **5 min** (B-108, in the Patroni DCS — verify with
`SHOW idle_in_transaction_session_timeout`) and it was in effect for the whole
2026-07-30 incident. Two reasons it did not help, both worth remembering:

* A session **waiting on a lock** is `active`, not `idle in transaction`. The
  timeout does not apply to waiters at all.
* It bounds each holder *individually*, and the queue drains one victim per
  timeout window. N abandoned waiters cost N × 5 min.

Tightening it shortens each step of the cascade; it does not stop the cascade.
The durable fixes are structural — do not hold a lock across work that can
stall.

## The structural fix already applied

B-849 moved `B-NNN` allocation off `pg_advisory_xact_lock` and onto the
`backlog_item_number_seq` sequence. `nextval` is atomic, never waits, and is not
rolled back, so that path can no longer serialise anything. `NumberAllocator`
was the only user of the *blocking* `pg_advisory_xact_lock`; the reconciler
(`Reconciler.Loop`) and `SwapReapWorker` use `pg_try_advisory_xact_lock`, which
cannot queue.

If this rule fires for a new call site, the question to ask is not "what should
the timeout be" but **"why is a lock held across something that can stall"**.

## Related

- `migration-lock-stuck.md` — the same physics on the `schema_migrations` lock
  (exampleapp, 2026-06-25).
- `db-capacity.md` — connection exhaustion, which a long wedge eventually causes.
