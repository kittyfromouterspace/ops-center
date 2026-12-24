# B-43: crons from `.opscenter/cron.yml` (cron design, phase 3)

Design: [cron-design.md](cron-design.md), option D and phase 3. Today crons are
declared over MCP/UI only, so they are not versioned with the app.

## Behaviour

- An app may ship `.opscenter/cron.yml` (format in docs/crons.md, as in the
  design: a default `timezone` and a `jobs` list). The builder validates it
  strictly and fails the build on any error, so a bad file never reaches an
  apply. A missing file means "no file-managed crons".
- The builder records the normalised file on the artifact
  (`build_artifacts.cron_file`, JSON; NULL = no file).
- `Cron.source` is `manual` (MCP/UI, the default) or `file`.
- When a project's `desired_version` changes (promotion, repin, rollback),
  `OpsCenter.Jobs.CronFileSync` syncs that version's file into the
  project's file-managed crons: create, update, delete. Manual crons are
  never touched. A file entry whose name belongs to a manual cron is refused
  (never overwritten) and shown on /drift. An entry the edge could not refuse
  (non-public, no deny key) is refused too (fail closed). `paused` is
  operator state and survives a sync. After a sync the edge deny map is
  pushed.
- `set_cron`/`delete_cron` on a file-managed cron are refused with a pointer to
  the repository file. pause, resume and run-now stay allowed (the design's
  operator override).
- /drift gets a "Crons: repository file vs DB" panel listing clashes, refused
  entries and any difference between the desired version's file and the
  file-managed rows (for example a sync that has not run or failed).

## Tests (first, red)

Sync create/update/delete; manual untouched; clash refused and reported;
paused kept; undeniable entry refused; edits to file-managed crons refused
(pause/run-now allowed); rollback to a version without a file removes the
file-managed crons; the intent change enqueues the sync; the drift panel lists
mismatches; the internal artifact API stores `cron_file`.

Builder (its own plan): parse and validate, fail the build on errors, ship the
normalised file.
