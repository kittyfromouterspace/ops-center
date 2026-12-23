# B-5264: environments phase 5, refresh test from live through anonymisation

Part of the B-5259 design (`docs/plans/environments-design.md`, "Refresh
test from live, with anonymisation"). Stacked on B-5263 (rules and
coverage). MySQL/MariaDB first; Postgres follows.

## Goal

Production-like data on test without real personal data leaving live. A raw
copy never reaches test: the dump lands in a scratch database that no app
can reach, is anonymised and verified there, and only then replaces test's
data.

## Steps (tests first for each)

1. `OpsCenter.Anonymise.Sql` (pure): the statements that apply the rules to
   the scratch database. Truncates first; then one `UPDATE` per table with
   every rule's `SET`. Values come from a keyed hash with a fresh random key
   per refresh (a parameter, never stored), so the same live value maps to
   the same fake value inside one refresh (joins and unique indexes
   survive) and to a different one next time. Fake emails go to
   `@example.invalid`. Lengths respect the column's maximum. `null` on a
   NOT NULL column writes the type's empty value. A rule the column type
   can't take (`hash` on a number, a fake on a date) is a plan error.
2. `OpsCenter.Anonymise.Verify` (pure judgement over counted facts): after
   the update, refused when any email-like column still holds an address
   outside `example.invalid`, or when a column kept with `keep` and
   classified personal or free text holds email-shaped values.
3. `OpsCenter.Environments.Refresh.request/2`: files an approval-only
   `refresh_test_from_live` proposal (authored by Ops Center, requester
   recorded, as for go live). Refused up front when the pair isn't linked,
   either side isn't MariaDB, or coverage of live's build isn't complete.
4. One-shot migration request: `ProjectIntent.migrate_requested_at`. The
   actuator's `run_migrations?/4` returns true when a request is newer than
   the VM's last start, whatever the peers say; the request is cleared once
   a VM of the project migrated after it. The refresh sets it, then recycles
   one test VM so test's migrations (test may be ahead of live) run against
   the new data.
5. `RefreshTestWorker` (proposal approved by a **person**):
   1. coverage again, against live's running build (fail closed);
   2. dump live's database from a replica when there is one
      (`mariadb-dump --single-transaction`), to a 0600 temp file;
   3. load it into `<test db>__refresh_<n>` on test's data host;
   4. apply the statements (truncates, then the updates in one transaction);
   5. verify; on any failure drop the scratch database and stop;
   6. swap atomically: one `RENAME TABLE` moves test's tables to
      `<test db>__old_<n>` and the scratch tables into test's database;
   7. request migrations and recycle one test VM;
   8. drop the old and scratch databases and the dump file; record who,
      when, live's build, the rules digest and the row counts in the
      proposal's outcome.
6. UI: a "Refresh test from live" button with the coverage verdict on the
   environments page of a linked pair. MCP `refresh_test_from_live(test)`.

## Out of scope (later)

- Postgres (`pg_dump`).
- Uploaded files: test keeps its own.
- Views, routines and triggers in the app database are not swapped in the
  first version; the refresh refuses a database that has them.

## Decisions during the build

- **Driver behaviour.** The database work sits behind `RefreshDb`, implemented by
  `MariaDBRefresh`. The unit tests pin the order of the steps, the refusals and
  the cleanup with a fake that records every call. An `external_containers` test
  runs a whole refresh against MariaDB 11.
- **Coverage is checked twice.** It is checked once when the refresh is filed
  (against live's schema) and again after the load (against the schema actually
  dumped). A column added in between stops the refresh before any rule runs.
- **Refresh writes replicate.** `sql_log_bin = 0` was dropped. A replica that
  missed the load but saw the updates or the swap would stop replicating, and
  replicas already hold live's data.
- **Own worker.** `RefreshWorker` runs every minute and is unique, so a
  long-running dump doesn't hold up go-live and promote.
- **Recycle goes through `FleetControl.recycle/2`.** When it is refused
  (cooldown, no healthy peer), the one-shot migration request stays set and the
  migrations run on test's next VM start. The outcome says which happened.
- **Events are refused too,** along with views, routines and triggers. The dump
  skips all four.
