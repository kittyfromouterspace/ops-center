# B-55 (core): file sync passes command and check-in fields through

The builder side (ops-center-builder, `cron_file.ex`) now ships command and
check-in jobs from `.opscenter/cron.yml`. `OpsCenter.Crons.FileSync` refused
their keys as unknown.

## Change

- `command`, `grace_s` and `alert_on_skip` join the file fields; absent
  means the resource default, as for every other field.
- The edge-deny check runs for http entries only: check-in and command
  crons have no path (same as `set_cron`).
- A command entry without `timeout_s` gets 300 s, set_cron's default for a
  command cron, rather than the http default.
- The resource (`CronKind`) still validates every entry; a refused entry
  fails closed and shows on /drift.

## Tests first

`cron_file_sync_test.exs`: a command entry, a check-in entry, a kind switch
in the file, and a bad argv refused while the rest syncs.

## Decisions during the build

- Core keeps its own argv rules (`CronKind.argv/1`) as the authority; the
  builder copies them so a bad file fails the build, not the deploy.
