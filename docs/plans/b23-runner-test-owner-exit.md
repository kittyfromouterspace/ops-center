# B-23: converger runner_test no longer borrows another test's sandbox

`test/ops_center/control_plane/converger/runner_test.exs` failed once in a
full gate with `DBConnection ... owner #PID<...> exited`, during
`Runner.run_tick → surface/3 → DivergenceRecorder.observed/4`.

## Why

The module is `ExUnit.Case, async: false` and checks out no sandbox, but
`run_tick` writes: test config sets `converger_divergence_writer: :any`, so
`DivergenceRecorder.observed/4` inserts into `converger_divergences` on
every surfaced divergence. With no owner of its own, the insert either
raises `OwnershipError` (rescued, so silently not recorded) or, when an
earlier `async: false` DataCase test left the sandbox in shared mode,
rides on that test's owner. If that owner is still being torn down, the
checkout exits with "owner exited". `rescue` catches the raise but not an
exit, so the test crashes. Which of the two happens depends on test order
and load.

## Change

- `RunnerTest` uses `OpsCenter.DataCase, async: false`, so it owns its
  sandbox and the recorder's writes are real.
- A test pins that surfacing records the divergence (it fails today: the
  write goes nowhere).

## Not in this change

The other flakes seen today under load (GitHubTokenTest "a token close to
expiry is minted again" returning the first token twice, and a
PushDevicesController 60 s timeout) have different causes; notes are in
the ticket comment.
