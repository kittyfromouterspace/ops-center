# B-5196 step 3: traffic reads split between the replica and the primary

Steps 1 and 2 moved reads that only display history. Traffic stayed on the
primary, because mission control and the traffic tab re-read right after a
rollup is written (`Traffic.broadcast_updated/1`). A replica a few seconds
behind would show the new bucket as missing until the next rollup.

## What is still being written

- `traffic_5m`: each 5-minute rollup replaces the last two closed buckets
  (`Traffic.due_buckets/1`, the oldest starts 10 minutes before the current
  bucket).
- `traffic_hourly`: maintenance re-folds the last two closed hours.
- `traffic_daily`: maintenance re-folds yesterday and today.

## The split

`Store.fresh_cutoff(grain, now)` is the start of the window that may still
change, with margin:

| grain | cutoff |
|---|---|
| five_min | current bucket - 30 min |
| hourly | current hour - 3 h |
| daily | today - 2 days |

Every page read (`series`, `runs`, `top`) splits `[from, to)` at the
cutoff. `[from, cutoff)` reads through `ReadRepo` (the replica when it runs);
`[cutoff, to)` reads from `Repo`. A range entirely on one side runs one query.

- `series` and `runs` return rows per bucket, so the two parts are
  concatenated in bucket order. The result is exactly the unsplit one.
- `top` sums per key over the range. Each part returns per-key sums without a
  limit, plus the p95 weighting terms (`sum(p95 * requests)` and the matching
  request count). The merge adds them per key, recomputes the weighted p95
  with the same integer division, ranks by the same order (ties by key) and
  applies the limit. The result is the unsplit one, except that a tie in the
  ranked column is broken by byte order rather than the database collation.
  The keys per part are bounded by the aggregate's per-bucket caps (20
  routes, 10 referrers, 20 countries).

The pages pass their own `now`, so the cutoff matches the range they ask for.
Writes, folds and partition maintenance stay on `Repo`.

## Tests first

- `fresh_cutoff/2` per grain.
- Without a replica, a range across the cutoff gives the same `series`,
  `runs` and `top` as the same range read whole, including a key that only
  reaches the top when both parts are added.
- With a stand-in replica (the test database outside the sandbox, as in
  step 1), rows written inside the test sandbox are invisible to it: a
  history bucket is read from the replica (not seen) and a fresh bucket from
  the primary (seen). That pins the routing.
- The step 2 source check for traffic changes to: page reads use `ReadRepo`
  for history; writes and maintenance do not use it.
