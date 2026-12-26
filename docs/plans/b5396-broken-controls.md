# B-5396: controls that do nothing, invented status, broken forms

Ticket: B-5396 (UI review 2026-12, item 5). Branch `fix/b5396-broken-controls`.

## Scope

Every visible button changes state or is gone; every status indicator comes
from data; input that cannot work is refused by the resource with a plain
message.

Crashes and broken forms (browser-confirmed):

1. Drift: opening the dispatch dialog crashes (`phx-target={self()}`); the
   reason never reaches the server. Make it a real form.
2. Incident: the draft textarea has no `name` and no form. Make it a form
   with a Save button.
3. Server detail: the status badge stays "online" after Drain.
4. Secrets: "Test resolve" shows nothing.
5. Approvals: Reject with an empty reason is silently ignored.
6. Stale flashes persist.

Invented state and dead controls (ticket body):

7. Layout: "Systems Nominal", mobile "ONLINE", "Cyber Command v2.0",
   "SEC-LVL", "SYS::ACTIVE": removed (only these texts are touched in
   `layouts.ex`; the sidebar belongs to B-5397).
8. `/vms` Restart: call the real restart action.
9. Atlas "Host services": derive from data or remove.
10. New API key copy button: `phx:copy` has no listener.
11. Server "Maintenance" tab (always empty) and Host security "File
    integrity" / "Process whitelist" cards (static text): removed.
12. Build page: "Fusebox RPC (server1)" names a decommissioned host.
13. Host security filters apply only on the next refresh.
14. Deployment detail checks status `:running`, which is not a Deployment
    status.
15. Settings "General" tab hard-coded values and "62 read-only" tools:
    `settings_live.ex` belongs to B-5401; left to that ticket and noted in
    the hand-back.
16. Mission settings: target server checkboxes missing (ticket comment 6):
    investigate; fix if it is a control defect.

Validation at the resource (not only in the browser):

17. Mission config: memory must be positive, port 1 to 65535, health path
    starts with `/`.
18. Environment variable name: letters, digits and underscore, not starting
    with a digit.
19. Ticket number: `B-<digits>`.
20. Cron schedule: an invalid expression gives a plain message, not an Ash
    error dump.

Seeds:

21. `priv/repo/seeds.exs`: `{:ok, nil}` matches `{:ok, _existing}`, so the
    Demo mission is never created on a blank install.

## Order

Validation and seeds first (risk paths, data integrity), then the two
crashing forms, then the remaining controls, then the layout texts last (to
keep the `layouts.ex` diff small against B-5397).

## Tests

Each fix is preceded by a commit with a failing test
(`test: ... (B-5396, failing)`), then `fix: ...`.

- Resource tests for 17 to 20 (create and update actions).
- LiveView tests for 1 to 6, 8, 10, 13, 14: element ids, not text.
- A seeds test that runs the script against an empty database.
- A layout test that the invented texts are gone.

## Migration

None expected: validations only. If one turns out to be needed it is
generated with `mix ash.codegen` and called out in the hand-back.

## Out of scope

`users_live.ex`, `settings_live.ex`, `nav.ex`, the sign-in pages (B-5399,
B-5401, B-5407, B-5397).
