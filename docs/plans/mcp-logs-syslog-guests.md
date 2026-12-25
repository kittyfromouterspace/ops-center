# MCP log tools: count a guest's syslog lines as its project's app logs

## Problem

Guests that are not BEAM apps (Laravel, Next.js, Flask, custom) send their
app logs as UDP syslog to the host's rsyslog. The opscenter-runtime PHP and
Node packages do this (`LOG_CHANNEL=opscenter`, `opscenter-runtime-exec
--syslog`). rsyslog forwards the lines to VictoriaLogs' syslog listener, which
stores the tag as `app_name` and the sender's hostname, which is the VM name
(`<slug with hyphens>-<12 hex artifact hash>`), as `hostname`. No `service`
field is set. BEAM apps ship JSON over HTTP with `service: <slug>` (B-313).

The web UI already matches both fields: `logs_live`, `mission_live` and
`log_analysis/context_builder` use `(service:X OR app_name:X)`, and
`VictoriaLogs.Client` copies `app_name` into `service`. The agent surface
does not:

- `get_vm_logs(project: X)` queries only `service:X`, so it returns only
  fusebox and console lines, never the app's own lines;
- `get_logs(project: X)` matches only `service:"X"`;
- `list_log_sources` puts every row with an `app_name` under `host_units`,
  so the project shows up as a host program named after its syslog tag.

An example_app on the nextjs stack has every Next.js line under `host_units`,
and `get_vm_logs` shows only its migrate output.

## Change

In `OpsCenter.Domain.FleetStatus`, which is pure and has unit tests:

1. One matcher for "the app logs of project X":
   `service:"X" OR (app_name:"X" AND hostname:~"^x-[0-9a-f]{12}$")`, where
   `x` is the slug with hyphens and regex-escaped. The hostname condition
   keeps host units that share a project's name out. The `fusebox` project
   and the `fusebox` host unit are a real example of such a pair. A plain
   `OR app_name:X` would mix them.
2. `get_vm_logs` and `get_logs(project:)` use that matcher. `get_vm_logs`
   also quotes the slug, as `get_logs` already does, and shows `hostname`
   when a line has no `host`.
3. `list_log_sources` groups by `(service, app_name, hostname)`. A row whose
   `hostname` is the VM name of its `app_name` counts as an app under that
   name. All other `app_name` rows stay host units.

No ingest change, no Ansible run, no new fields. It takes effect when the
release rolls out.

## Not in this change

- Shipping PHP and Node logs as JSON with `service` (runtime parity with
  B-313). That belongs to opscenter-runtime.
- An rsyslog ruleset that gives guest UDP input its own ruleset. That needs
  an Ansible run. Today guest lines also land in the host's own syslog
  files, and a guest can claim any `hostname` and `app_name`.

## Tests

`test/ops_center/domain/fleet_status_logs_test.exs`. They are written first
and fail on main:

- `build_logs_query(project:)` includes the guest syslog clause, with the
  slug escaped;
- `vm_logs_query/2` (newly public) matches the same lines and ANDs in a
  filter;
- `summarize_sources/1` lists a guest syslog row as an app, keeps
  `fusebox` on `server1` as a host unit, and sums one project's `service`
  rows and `app_name` rows into one entry.

## Live check after rollout

- `list_log_sources(since: "3h")`: a syslog project appears under `apps`
  and no longer under `host_units`.
- `get_vm_logs(project: <nextjs project>)` returns its Next.js lines.
- `get_logs(project: "fusebox")` returns no `[serverN fusebox]` host lines.
