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

MySQL/MariaDB databases are covered first; Postgres follows.
