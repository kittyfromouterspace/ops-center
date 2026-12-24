# B-21 follow-up: cron administration on the project page, and quiet skips

## Goal

Operators can manage a project's crons from the project page instead of only
over MCP, and choose per cron whether skipped slots raise an alert.

## Changes

### 1. Skipped-runs toggle (`alert_on_skip`)

- New `Cron` attribute `alert_on_skip`, boolean, default `true` (today's
  behaviour holds for every existing cron).
- `false`: a newest slot recorded `skipped_missed` no longer raises
  `CronMissed`, and a newest scheduled slot recorded `skipped_overlap` no
  longer raises `CronOverrun`. The other shapes still alert: a scheduler that
  stopped acting on due slots (`CronMissed`), and a run still `running` past
  its timeout (`CronOverrun`). Those mean something is broken, not that a slot
  was skipped on purpose.
- Settable through `set_cron` (MCP and UI), shown as a flag in the tab and in
  `list_crons`, documented in `docs/crons.md`.

### 2. Administration in the CRONS tab

- The tab moves into its own LiveComponent
  (`OpsCenterWeb.MissionLive.CronsComponent`), so `mission_live.ex` only
  renders it.
- Admins get a form to create a cron and edit an existing one, covering every
  `set_cron` field, and a delete button with a confirm.
- Every write goes through `OpsCenter.Domain.CronControl` (admin policy and
  audited `OperatorAction` rows), never straight to the Ash resources.
  Results show in a status box inside the tab (the layout's flash does not
  reliably carry a component's messages after a form submit): `set_cron`'s
  warnings (missing `secret_env`, missing or inactive binding) in a warning
  box; refusals (a path the edge can't refuse, an invalid schedule) as an
  error that keeps the form open.
- Non-admins see the table and the run history, no controls; a write event
  from a non-admin is refused by the CronControl policy.

### 3. Run history

- Each row can expand to show its last 20 runs: slot, trigger, started,
  duration, status, HTTP status, replica, attempts, and the bounded error
  class. Never a response body (removed for GDPR in #120).
- The `cron_runs` MCP description stops claiming bodies are in VictoriaLogs.

### 4. Empty state

"No crons yet." plus the create button for admins, and a pointer to
`set_cron` for MCP.

## Tests (written first)

- Rules: with `alert_on_skip: false`, `skipped_missed` and `skipped_overlap`
  produce no finding; the scheduler-behind and stuck-run shapes still do.
- `set_cron` accepts `alert_on_skip`, keeps it on partial updates, and
  `list_crons` shows the quiet flag.
- LiveView: an admin creates, edits and deletes a cron (each leaves an
  `OperatorAction`); warnings and refusals surface as flashes; history shows
  runs without bodies; a non-admin sees no controls and a forged event is
  refused.

## Found on the way

`CronControl.attrs/2` filtered optional fields with `v = Map.get(args, f)`
inside a comprehension, which also drops `false`. So `public: false`,
`retry: false` and `paused: false` were ignored on update: a cron set public
could not be made edge-refused again through `set_cron`. Fixed with a test.

## Out of scope

Check-ins (B-42), `.opscenter/cron.yml` (B-43) and command crons (B-44)
are separate tickets.
