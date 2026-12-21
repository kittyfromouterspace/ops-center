# B-5134: release channel checks every 10 minutes, plus "check now"

## Problem

`ReleaseChannel.Poller.maybe_check/1` lists the platform tags at most once an
hour. After a release is tagged, an operator can wait up to an hour before the
approval appears, with no way to ask for a check now.

## Change

- `Poller` interval 3600 s → 600 s. A check is one tag listing per platform
  repo (three GitHub API calls; a stored GitHub token is used when present),
  so 18 calls an hour stays far below the unauthenticated limit of 60.
- `Poller.check_now/1`: runs `check/1` and says what happened: `found`
  (a new release, its version), `nothing_new`, `off`, `paused`, `rolling_out`
  or `error` (the check's `last_error`), plus when the next automatic check is
  due.
- Admin action `ReleaseChannel.check_now`, MCP tool `check_release_channel`
  (operator write, admin-gated like `set_release_channel`; read back with
  `release_channel_status`).
- Docs: runbook "every 10 minutes" and the tool; `docs/upgrading.md`
  Unreleased.

## Tests (first)

- The automatic check waits 10 minutes, not an hour.
- `check_now`: finds a new tag at once; reports off / paused / rolling out
  without finding anything; only an admin may run it.
