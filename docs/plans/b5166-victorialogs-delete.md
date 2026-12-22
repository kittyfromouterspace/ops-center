# Delete leaked log entries from VictoriaLogs (B-5166 follow-up)

## Problem

B-5166 stops secrets from reaching the log store. Entries already shipped
stay readable until retention drops them (30 days), by anyone or any agent
with select access. VictoriaLogs (v1.52+) can delete matching entries
(`/delete/run_task`), but only with `-delete.enable`, and nothing in the role
turns it on. A hand-run `curl` on a host would break the "change hosts only
through code" rule.

## Change

- Role `victorialogs`: a new `victorialogs_delete_enable` flag (default
  `false`). When it is on:
  - the role creates `delete.key` once on the host (random, 0640
    root:victorialogs, never overwritten, never leaves the host);
  - the store, and only the store, gets `-delete.enable` and
    `-deleteAuthKey=file://.../delete.key`;
  - the insert frontend never gets delete;
  - verification: a delete request without the key is refused (401).
  When it is off, the key file is removed.
- `tasks/delete.yml` in the role, run by `playbooks/victorialogs-delete.yml`:
  - Takes `vl_delete_filter` (LogsQL), which must contain `_time:` so a
    delete is always time-bounded.
  - Dry run by default: it prints only the match count per host, never
    content.
  - With `vl_delete_confirm=true` it refuses more than `vl_delete_max` (default
    100) matches, starts the task, polls `/delete/active_tasks` until it is
    done, then asserts that 0 entries match.
  - Every request that carries a credential is `no_log`.

## Tests

- Run the playbook against a local VictoriaLogs v1.55.0 with canary lines:
  the dry run counts, the confirmed run deletes the matches, a
  non-matching line survives, a filter without `_time:` is refused, and
  output never contains a canary.
- `ansible-playbook --syntax-check`.
