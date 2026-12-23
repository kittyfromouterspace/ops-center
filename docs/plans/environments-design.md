# Design: test and live environments per project (B-5259)

Status: design, for discussion. No code yet.

## Goal

A project starts with a **test** environment, and later **goes live** with a
switch, like "go live" in a payment provider's dashboard. Both environments
show on **one mission page**. Live is set up like test (two instances on
different servers), possibly with more RAM, on the domain without `test.`.

While both run, a person can **refresh test from live through an
anonymisation step**, so that work happens on production-like data without
real personal data.

## Decisions (owner, 2026-12-23)

| Question | Decision |
|---|---|
| Live data at go-live | Empty database. Migrations create the structure; no data is copied. |
| Secrets at go-live | All new: platform-generated ones are generated again, and every app secret gets a live value entered by a person. Non-secret config is copied. |
| Versions after go-live | Test keeps deploying every build. Live runs only builds that test has run, and moves on a **promote to live** approval. |
| Test after go-live | Stays up as staging. |
| Production-like data | Live → test refresh, always through anonymisation, never a raw copy. |
| Live without test | Possible. A project can be created as live directly, and a test environment can be added to it later. |
| First database engine | MySQL/MariaDB first; Postgres follows. |
| Where rules live | In the app's repo, next to its migrations, so a schema change and its rule land in the same commit. |

## What exists today (core main, 2026-12-23)

- `Project` has `slug` as its only identity, with no environment or parent
  field. `mission_group` is free text that only groups rows on /missions.
  `MissionLive` shows one project per slug.
- `artifact_source_slug` (B-193) already lets one project run another
  project's builds: `MirrorArtifactToDependents` mirrors each ready artifact.
  `ProjectIntent.version_pinned` plus `repin_project` hold and move a version.
- Config is `Project.config` (tier 3, refuses secret-shaped values).
  Bindings are `ContainerBinding` rows keyed by `project_slug`; values are
  `Secret` rows keyed by `[service, key]`. Nothing copies them between
  projects.
- `ProvisionWorker` generates the platform secrets under `service = slug`
  and creates the DB (or, in `:ansible` mode, checks that it was declared).
- Sizing is `memory_mb` / `cpu_units` per project, with per-placement
  overrides. Instances follow `target_servers`, one per server.
- DNS is manual. Certificates follow from `RequestCertificates` (B-36) once
  a provisioned project has a name.
- There is no DB copy or anonymisation in core.
- `GitHubProvisioner.project_for_repo/1` returns the **first** project for a
  repo, so two projects can't both take push webhooks from one repo.

## Model

An environment stays a full `Project`: its own slug, network, DB role,
secrets, bindings, placements, certificates and alerts. Everything that
already works per slug keeps working. Two attributes are added:

- `environment`: `:test | :live | nil`. `nil` covers platform projects and
  every project that exists today; nothing changes for them.
- `environment_of`: on a live project, the slug of its test project. A live
  project has exactly one test project and the other way round
  (identity `[environment_of]` where `environment == :live`).

**Live without test.** A project can be created with `environment: :live` and
no `environment_of`: it behaves like a project today, with the LIVE side
only. Its mission page offers **Add test environment**, the go-live wizard
in reverse: it creates a test project (`test.` prepended to the domains, one
small instance by default, new secrets, an empty database), makes test the
build source, and links the two. From then on the pair works as below.

Slugs: test keeps its slug. Live gets the base name, or a slug chosen in the
go-live wizard (default: the test slug without a `_test` suffix, if it has
one; otherwise `<slug>_live`).

Live sets `artifact_source_slug = <test slug>` and `version_pinned = true`.
It has no repo webhook of its own, which sidesteps the one-project-per-repo
lookup, and it can only run artifacts that test built.

## Mission page

`/missions/:slug` resolves either slug of a pair to the same page, with a
**TEST | LIVE** switch at the top (live is first once it exists). Every tab
(CONFIG, DATABASE, DOMAINS, CRONS, LOGS, ...) shows the selected
environment. A strip above the tabs shows both at a glance: version and
health of each, and whether live is behind test.

Before go-live the switch shows **LIVE: Go live →**, which opens the wizard.

/missions shows one row per pair.

## Go-live wizard

A LiveView wizard. Each step can be saved and resumed, and nothing is
created until the last step. The last step files an `/approvals` proposal;
nothing reaches a server before a person approves it.

1. **Domains.** Proposed: every test name with a leading `test.` removed
   (`test.example.org` → `example.org`), editable. Each name shows whether its
   DNS already points at the edges. A name that doesn't is allowed; its
   certificate is issued once the record is set.
2. **Instances.** Servers: two, defaulting to test's servers. A warning shows
   if both live instances would share a server. RAM and CPU default to test's
   values, with a one-click "×2 RAM". Placement overrides from test's
   composition are copied.
3. **Config.** Test's tier-3 config is copied, shown as a list. Each key can be
   changed for live (e.g. `APP_ENV=production`). Keys that name the test domain
   are rewritten to the live domain and highlighted.
4. **Secrets.**
   - Platform secrets (DB password, `SECRET_KEY_BASE`, signing keys, the
     release cookie) are generated by provisioning, as today.
   - Every other binding of test is listed by env var name, with no values.
     Each needs a live value, entered by a person on Settings → Secrets under
     `service = <live slug>`.
   - The wizard creates the live bindings, staged (inactive) until their
     value exists (the B-34 staged-binding pattern).
   - A binding that test takes from a shared service, such as an email
     provider account, is listed too. It's kept shared only when someone
     ticks "same account for live".
5. **Database.** Empty. The engine and DB name follow test. The first boot runs
   migrations, as every first deploy does. In `:ansible` mode the wizard shows
   the `group_vars` lines that must exist first, and blocks until the pre-check
   passes.
6. **Version.** Live is pinned to the artifact test runs now.
7. **Review.** Shows every row that will be created, then files the approval.

On approval, `GoLiveWorker` creates the live project and its bindings and
config, runs `provision_project`, waits for both instances to be healthy,
and requests certificates. Progress shows on the live side of the mission
page. A failed step stops with the reason shown; retrying is idempotent.

**Go-live checklist.** Live counts as "live" only when every app secret has
a value, every domain resolves to the edges and has a certificate, and both
instances are healthy. Until then the page shows the open items.

## Promote to live

- The VERSIONS tab on live shows test's history and marks the version live
  runs. **Promote** files an approval for one artifact hash that test has run
  healthily, by default the one it runs now. On approval: `repin_project` on
  live.
- Promote also shows **config drift**: keys and bindings that exist on test
  but not on live. A missing binding blocks the promote, because the new
  version may need it.
- **Roll back** is a promote to an older hash.

## Refresh test from live, with anonymisation

The point is production-like data on test **without real personal data
leaving live**. A raw copy never reaches test.

**Rules.** The rules live in the app's repository, next to its migrations,
in `.opscenter/anonymise.yml`. A migration that adds a column and the rule
for that column land in the same commit and are reviewed together. Ops
Center reads the file from the artifact that **live** runs, because the dump
comes from live's schema. The DATABASE tab shows the rules and the coverage
result read-only. Each rule is `table.column → strategy`:

| Strategy | What it does |
|---|---|
| `keep` | Unchanged. Must be chosen explicitly. |
| `null` | Set to NULL (or the column's empty value). |
| `fake_name`, `fake_email`, `fake_phone`, `fake_address` | Realistic fake values. Emails go to `@example.invalid` and stay unique per row. |
| `hash` | A stable keyed hash, so joins and uniqueness survive. The key is new for every refresh and is never stored. |
| `fixed:<value>` | One constant, e.g. one known test password hash for every user. |
| `truncate_table` | Empties a table: sessions, tokens, audit or log tables. |

**Coverage check, fail closed.**
- Before each refresh, the schema is read and every column is classified.
  Names and types that look personal (name, email, phone, address, birth,
  iban, tax, note, comment, ip, health, diet, ...) and every free-text column
  need a rule.
- A refresh with an uncovered column is refused, and the list is shown. A new
  migration that adds a personal column blocks the next refresh until its
  rule is committed.
- The build already runs this check against the migrated test schema and
  shows uncovered columns on the PIPELINE tab, so the gap shows up at commit
  time rather than at the next refresh.
- Columns that hold special-category data (health, religion and the like)
  default to `null`. `keep` is refused for them.

**Flow** (`RefreshTestWorker`, behind an `/approvals` proposal):
1. Dump live from the **replica** where there is one, so live isn't loaded.
   MySQL/MariaDB first (`mariadb-dump --single-transaction`), Postgres
   (`pg_dump`) in a later phase.
2. Restore into a scratch database. Only the worker's role can reach it; it's
   never routed or bound to any app.
3. Apply the rules in one transaction. Then check: every `keep` column
   compared with live has no row-level match on the personal patterns, and no
   live email domain appears in any email-like column.
4. Pause test, swap its database for the scratch one (rename), run test's
   migrations (test may be ahead of live), resume test.
5. Drop the old test database and the dump file. Record who, when, which live
   snapshot and the rule set's hash.

**Around it:**
- Test never sends to real people: outgoing mail goes to a catch-all (e.g.
  Mailpit), and payment and other provider keys on test are test-mode keys,
  as the secrets step already enforces.
- Uploaded files (object storage, a volume) are out of scope for the first
  version: test keeps its own files, and records that point at live-only
  files show as missing.
- The refresh is admin-only, and the mission page shows when test was last
  refreshed and with which rule set.

## Platform touch points

| Area | Change |
|---|---|
| `Project` | `environment`, `environment_of`; MCP `add_project` gains `environment` |
| MCP | `go_live` (files the proposal), `promote_to_live`, `refresh_test_from_live`, `set_anonymisation_rule`, `list_anonymisation_rules` |
| Alerts | Live alerts keep their severity; test alerts drop one level by default |
| Backups | Live is backed up. Test is not by default, since it can be refreshed. |
| Crons | Copied to live at go-live, paused. They start when the checklist is complete. |
| Webhooks | Unchanged: only test takes pushes; live mirrors test's artifacts |

## Phases

1. **Model and page:** the two attributes, live-only projects, linking an
   existing pair by hand (MCP), and the TEST | LIVE switch.
2. **Go-live wizard and checklist**, and its reverse, **Add test
   environment**, for live-only projects.
3. **Promote to live**, with config drift.
4. **Anonymisation rules file and the coverage check** (build-time and on the
   DATABASE tab), without a refresh. Useful on its own: it shows where
   personal data lives.
5. **Refresh test from live**, MySQL/MariaDB first, then Postgres.

Each phase is its own ticket and PR, test-first.

## Answered questions

- **Live without test:** possible (see Model), with "Add test environment"
  later.
- **First engine:** MySQL/MariaDB; Postgres in a later phase.
- **Rules:** `.opscenter/anonymise.yml` in the app's repo, next to the
  migrations; checked at build time and enforced at refresh time.
