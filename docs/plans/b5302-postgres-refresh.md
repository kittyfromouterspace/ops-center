# B-5302: refresh test from live for Postgres projects

Phase 5 (B-5264) refreshes a MySQL/MariaDB test database from live through
anonymisation. This adds Postgres, the second half of the B-5259 decision
("MySQL/MariaDB first, Postgres later").

## Owner decisions (2026-12-24)

- **Swap by renaming databases.** Live's dump is loaded and anonymised in a
  scratch database no app can reach, as for MariaDB. The swap then stops new
  connections to test, ends test's sessions and renames test to
  `<db>__old_<n>` and the scratch database to `<db>` in one transaction.
  The app reconnects by itself; test sees a short blip. The old database is
  dropped afterwards.
- **Admin steps run over SSH as `postgres` on the Patroni leader**, the path
  that creates Postgres project databases today (`SshProvisioner`).
  `pg_dump` and `pg_restore` run on the host, so the dump never leaves it,
  and core needs no new database superuser credential.

## Change

1. **SQL dialect.** `Anonymise.Sql.plan/2`, `set_key/1`, `q/2` and
   `Anonymise.Verify.queries/2` take a dialect (`:mysql`, the default, or
   `:postgres`). Postgres values come from
   `encode(sha256(convert_to(current_setting('anon.key') || value::text, 'UTF8')), 'hex')`,
   the key is set with `set_config('anon.key', $1, false)`, identifiers are
   double-quoted, the email check uses `~`, and column types are Postgres
   `udt_name`s (`varchar`, `text`, `citext`, `int4`, `timestamptz`, `jsonb`).
   Fixed values stay parameters (`$1..$n` per statement).
2. **Engine gate.** `Anonymise.running_rules/1` accepts Postgres projects,
   and the live-schema reader picks the engine's driver.
3. **`PostgresRefresh`** implements `RefreshDb`. Every step is one `psql`,
   `pg_dump` or `pg_restore` run as `postgres` on the leader over SSH; the
   runner is injectable so tests pin the command sequence without a server.
   - `source_server` and `home_server`: the majority-confirmed Patroni
     leader's host. A Patroni replica is a read-only standby on another
     host, and loading needs the dump on the leader, so dumping there keeps
     the file on one host.
   - `unsupported_objects`: views, materialized views, functions and
     procedures not owned by an extension, triggers (not internal), and
     event triggers. The refresh refuses them, as for MariaDB.
   - `dump`: `pg_dump -Fc --no-owner --no-privileges` to a 0600 file under
     the postgres home, named after the refresh. `load` restores it with
     `pg_restore --no-owner --no-privileges --exit-on-error` and removes it.
   - `create_database`: owned by `postgres`, `CONNECT` revoked from PUBLIC.
   - `apply`: one `psql --single-transaction` script: set the key, the
     truncates, the updates. SQL reaches the host base64-encoded on the
     command line and is decoded into `psql`'s stdin; values are rendered as
     literals with `standard_conforming_strings = on` (quotes doubled, NUL
     refused).
   - `swap`: copies test's database owner, hands the scratch database and
     every relation in its `public` schema to that owner, then
     `ALLOW_CONNECTIONS false` on test, ends its sessions, renames both in
     one transaction and allows connections on the new test.
   - `drop`: `DROP DATABASE IF EXISTS … WITH (FORCE)`.
4. **`Refresh`** picks `MariaDBRefresh` or `PostgresRefresh` by the
   project's engine, and passes the driver's dialect to `Sql` and `Verify`.

## Tests first

- `anonymise/sql_postgres_test.exs`: the Postgres plan runs against the test
  database (a temporary table) and gives the expected shapes: fake emails end
  in `@example.invalid`, NULL stays NULL, lengths are cut, the same value
  maps to the same fake within one key, fixed values are parameters.
- `infrastructure/postgres_refresh_test.exs`: with a fake runner, the
  command sequence of each step, identifier validation, literal escaping,
  and the swap's order (owner, block, terminate, rename, allow).
- `environments/refresh_test.exs`: a Postgres pair is no longer refused, and
  the driver is chosen by engine.

## Out of scope

- Postgres schemas other than `public` (refused when a table lives elsewhere).
- Large objects (`pg_largeobject`): refused like views.

## Decisions during the build

- **The key is set with `SET anon.key = '…'`.** The first version wrapped
  `set_config` in `SELECT FROM (…) WHERE false` to keep the key out of
  psql's output; the integration test showed Postgres folds the constant
  `WHERE false` and never sets it. `SET` prints nothing and is evaluated.
- **The old database stays closed to connections** (`ALLOW_CONNECTIONS
  false` travels with the rename) until it is dropped, so no app reaches it
  by accident. Recovering from it means allowing connections by hand.
- **`Anonymise` no longer gates on the engine.** `db_engine_of/1` only knows
  MariaDB and Postgres, both supported now; the `:not_mariadb` reason is
  gone. Instead `Refresh.execute/3` refuses a pair whose engines differ.
- **Ownership goes to test's database owner**, read from `pg_database`
  (`datdba`), and must be a plain identifier. Sequences owned by a column
  move with their table; standalone enums, domains and range types move too.
  If test's database had the default ACL, `CONNECT` goes back to PUBLIC on
  the new one; a custom ACL is not copied (the scratch database had PUBLIC
  revoked).
- **`citext` and `xml` count as free text** in the classifier, next to
  `text`, `json` and `jsonb`.
- **An integration test** (`postgres_refresh_integration_test.exs`, tag
  `:external_containers`, excluded by default like the MariaDB one) runs the whole driver against the
  local test cluster with a local runner instead of SSH.
