# Anonymisation rules

A test environment can be refreshed with production-like data from its live
environment (B-5259). That data always passes through anonymisation first;
a raw copy never reaches test. What to do with each column is written down
in the **app's own repository**, next to its migrations, so a migration that
adds a column and the rule for that column are reviewed together.

## The file

`.opscenter/anonymise.yml`:

```yaml
version: 1
tables:
  users:
    email: fake_email
    name: fake_name
    phone: fake_phone
    password_hash: "fixed:<a known test password hash>"
    newsletter_opt_in: keep
  orders:
    shipping_address: fake_address
    customer_ref: hash
    notes: "null"
  sessions: truncate_table
  password_resets: truncate_table
```

| Strategy | What it does |
|---|---|
| `keep` | Unchanged. Must be chosen explicitly. Refused for special-category columns. |
| `null` | NULL (or the column's empty value). Quote it (`"null"`) or write `null`. |
| `fake_name`, `fake_email`, `fake_phone`, `fake_address` | Realistic fake values. Emails go to `@example.invalid` and stay unique per row. |
| `hash` | A stable keyed hash, so joins and uniqueness survive. The key is new for each refresh and never stored. |
| `fixed:<value>` | One constant for every row, e.g. a known test password hash. |
| `truncate_table` | Empties the whole table (sessions, tokens, logs). |

The builder reads the file from the commit it builds and reports it with the
build, so the rules always match the schema of the build that runs.

## Coverage

Ops Center reads the database schema (column names and types, never values)
and classifies each column:

- **special category** (health, medical, allergies, diet, religion,
  ethnicity, sexuality, union membership, biometric, genetic, disability):
  defaults to `null`; `keep` is refused.
- **personal** (names, email, phone, address, birth date, IBAN, tax code,
  passport and ID numbers, IP addresses, notes, comments): needs a rule.
- **free text** (`text`, `json` and similar types): needs a rule, since it
  can hold anything.
- **other** (ids, counts, flags, timestamps): kept unless a rule says
  otherwise.

The check fails closed: a refresh with an uncovered column is refused. The
result is shown on the mission's DATABASE tab, and on the PIPELINE tab of a
test project, so a new column without a rule shows up next to the build that
added it. The classifier errs towards flagging; a false positive costs one
`keep` line.

MySQL/MariaDB and Postgres databases are covered (Postgres: B-5302). On
Postgres the schema is read from the `public` schema; tables in other
schemas are refused by the refresh.

## Refreshing test from live

On the environments page of a linked pair (`/missions/<slug>/environments`),
or with the MCP tool `refresh_test_from_live`, a fleet operator files a
refresh. Nothing happens until a person approves it on /approvals. Then:

1. Live's database is dumped. MySQL/MariaDB: `mariadb-dump
   --single-transaction`, from a replica when one is running and caught up.
   Postgres: `pg_dump -Fc --no-owner --no-privileges`, run as `postgres` on
   the Patroni leader over SSH, into a 0600 file under the postgres home; the
   dump never leaves that host.
2. The dump is loaded into a scratch database (`<test db>__refresh_<n>`) on
   test's data host (Postgres: `pg_restore --exit-on-error`, then the file is
   removed). No app user has access to it.
3. Coverage is checked again against the schema just loaded, and the rules
   are applied: truncates first, then the updates in one transaction. Fake
   values come from a keyed hash with a fresh random key for each refresh,
   never stored, so joins and unique indexes survive.
4. Checks run on the result: no email-like column may hold an address
   outside `example.invalid`, and no kept personal or free-text column may
   hold email-shaped values. Only counts leave the database.
5. The swap. MySQL/MariaDB: one `RENAME TABLE` moves the anonymised tables
   into test's database. Postgres: the scratch database and every object in
   its `public` schema are handed to the owner of test's database; then
   test stops taking connections, its sessions are ended, and both databases
   are renamed in one transaction (test → `<test db>__old_<n>`, scratch →
   test). The app reconnects by itself after a short blip. A failed rename
   lets connections back into test, which keeps its data.
6. Test's migrations are requested and one test VM is recycled, so a test
   that is ahead of live migrates the refreshed data.
7. The old tables (Postgres: the old database), the scratch database and
   the dump are dropped.

Any failure before the swap drops the scratch database, and test keeps its
data. Views, routines, triggers and events in live's database are refused
for now; on Postgres so are materialized views, event triggers, tables
outside `public` and large objects. Live and test must run the same engine. The refresh's writes replicate like any other write.
