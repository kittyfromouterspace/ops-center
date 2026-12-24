# B-5263: environments phase 4, anonymisation rules and coverage

Part of the B-5259 design (`docs/plans/environments-design.md`, "Refresh
test from live, with anonymisation"). Stacked on B-5262. No refresh yet
(B-5264): this phase shows where personal data lives and whether every
such column has a rule.

## The rules file

`.opscenter/anonymise.yml` in the app's repo, next to the migrations:

```yaml
version: 1
tables:
  users:
    email: fake_email
    name: fake_name
    phone: fake_phone
    password_hash: "fixed:<a known test hash>"
    newsletter: keep
  orders:
    shipping_address: fake_address
    customer_ref: hash
    notes: "null"
  sessions: truncate_table
```

Strategies: `keep`, `null`, `fake_name`, `fake_email`, `fake_phone`,
`fake_address`, `hash`, `fixed:<value>`, `truncate_table` (a whole table).

## Steps (tests first for each)

1. `OpsCenter.Anonymise.Rules.parse/1`: YAML text to rules, with every error
   named (unknown strategy, bad table or column name, wrong shape, version).
2. `OpsCenter.Anonymise.Classifier`: a column is `:special` (health, religion,
   ethnicity, sexuality, union, biometric, genetic, diet, allergy, ...),
   `:personal` (name, email, phone, address, birth, iban, tax code, passport,
   ip, note, comment, ...), `:free_text` (text, json and similar types) or
   `:other`.
3. `OpsCenter.Anonymise.Coverage.check/2`: columns plus rules. Fail closed:
   - a personal or free-text column without a rule is **uncovered**;
   - a special-category column without a rule **defaults to null**; `keep`
     on one is **refused**;
   - a truncated table covers all its columns;
   - rules for tables or columns the schema doesn't have are listed as stale
     (a warning, not a failure).
4. Where the rules come from: the build. The builder reads
   `.opscenter/anonymise.yml` from the commit it builds and sends it with the
   build report; core stores it on the build (`anonymise_rules`, capped). So
   the rules always match the schema of the build that runs. (Builder change:
   a separate PR in ops-center-builder.)
5. Schema: `MariaDBAdmin.columns/2` reads `information_schema.COLUMNS` of the
   project's database on its home data host. MySQL/MariaDB first; Postgres
   later.
6. `OpsCenter.Anonymise.coverage_for/1`: rules of the build the project runs,
   the schema of its database, the check. Says plainly when something is
   missing (no rules file, not MariaDB, database not reachable).
7. UI, read-only: a panel on the DATABASE tab with the rules and the
   coverage; the same panel on the PIPELINE tab of a test project, so a
   migration that adds a personal column without a rule shows up there.
