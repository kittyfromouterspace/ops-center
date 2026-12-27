# B-35: a probe with a long error is still recorded

## Why

`PublicEndpointProbe` records each probe in `public_endpoint_status`. For a
domain whose TLS fails, `inspect(reason)` of the Mint/Req error runs well past
255 characters. The column was created as `character varying(255)` by the
v1.1 baseline migration (the Ash snapshot already says `text`, so codegen sees
no change to make), and the insert fails with Postgrex 22001. Every probe of
exactly the broken domain is dropped, about every 30 s on each node; the status
page shows nothing or stale data for it. Seen for a test project's domain on
2026-12-23.

## What

1. Migration: `ALTER TABLE public_endpoint_status ALTER COLUMN error TYPE text`
   (no rewrite of data; down converts back with a cut to 255).
2. `PublicEndpointStatus` `:create` truncates `error` to 1 000 characters,
   keeping the start (it names the error), so a pathological error can neither
   fail the insert nor bloat the table. One place, for both error paths in the
   probe (`inspect(reason)` and `Exception.message(e)`).
3. Tests first (`test/ops_center/domain/public_endpoint_status_test.exs`):
   - a 1 000-character error is recorded unchanged;
   - a 5 000-character error is recorded, cut to 1 000, start kept.

## Not here

`recollect_conflicts.reason` is the only other free-text column the baseline
left at `varchar(255)`; noted on the ticket, not changed here.
