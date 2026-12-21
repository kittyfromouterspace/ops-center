# B-5112: show pending updates instead of plain green

## Why

During the v1.1.15 rollout on an installation, `ops_center` showed green
while the release was waiting for `build_agent`. The builder was held by the
swap rate limit (`:await_swap_ratelimit`), because a config change ten minutes
earlier had started the rate-limit clock.

The rollout repins `fusebox`, `build_agent` and `ops_center` one at a time.
Until it is a project's turn, its intent still names the old version, so the
project really is converged with it. Only the project currently swapping
shows drift, in red, with no reason. Nobody can see that an update is coming,
or why it waits.

A GitHub head ahead of the deployed source has a flag (`github_drift?` in
`OpsCenter.Drift`), but only the Drift page and the project page show it.

## Design

### `OpsCenter.PendingUpdates`

`compute/2` is pure. It takes projects, intents, replicas, reconciler
decisions, the open release candidate and the GitHub head states, and returns
`%{project_id => pending}`.

The sources, in order (the first that applies is the kind):

1. **Release.** A candidate in `:awaiting_approval` or `:rolling_out` has an
   artifact for the project's slug and that step is not `"done"`. The step is:
   - `:awaiting_approval` while the release waits for a person;
   - `{:waiting_for, slug}` while an earlier platform project
     (`ReleaseChannel.Poller.platform/0` order) is not done;
   - `:starting` when it is next but not yet applied;
   - `:applied` while the reconciler moves it.
2. **GitHub.** The head SHA differs from `intent.desired_source_ref`, the
   intent is not version-pinned, and the head was checked after the desired
   version was set (an older head is stale, not ahead).
3. **Hold.** A replica is behind its intent and its latest reconciler
   decision is a hold: `:await_swap_ratelimit`, `:await_deploy_settle`,
   `:await_build_quiesce`, `:await_peer_serving`.

A hold is also attached to a release or GitHub pending when present. Where
the reconciler's own rule gives an end time, the pending carries `until`:

- rate limit: `replica.last_apply_attempted_at` +
  `Reconciler.max_swap_interval_seconds/1`;
- settle: `intent.desired_version_set_at` +
  `Reconciler.deploy_coalesce_seconds/1`.

Each pending has a one-line `label`, for example
"release v1.1.15: waiting for build_agent" or
"release v1.1.15 rolling out, rate-limited until 16:36 UTC".

`load/1` reads the inputs (as the actor, or `authorize?: false` for MCP) and
calls `compute/2`. Finished, failed, rejected, rolled-back and superseded
releases are never pending. A `:ready` release in notify mode is not pending
either: nothing will move without a person.

### Where it shows

- `MissionControl` project summaries carry `pending`, and the pill becomes
  `:updating`:
  - instead of `:ok` when anything is pending;
  - instead of `:drift` when the drift has a hold or is an applied release
    step (a known, self-releasing rollout). Drift with no known reason stays
    `:drift`.
- Sidebar dot and Missions page: an `UPDATING` pill with the label as its
  title.
- Project page, Desired State card: a "Pending update" field with the label.
- Mission Control: one line while a release is open, with each platform step
  (done, rolling out with its hold, waiting).
- `/api/v1/mission-control`: `pending` on each project summary.
- MCP `deployment_status`: `pending` (the label) on each row.

No new tables or migrations.

## Tests first

- each source sets the marker, with its step or `until`;
- a converged project with nothing pending stays `:ok`;
- finished, failed and rolled-back releases are not pending;
- a GitHub head checked before the desired version was set is not pending;
- a pinned intent with GitHub ahead is not pending;
- drift without a hold stays `:drift`, drift with a hold is `:updating`;
- `deployment_status` rows carry `pending`.
