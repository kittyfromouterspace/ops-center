# B-4874: self-update from signed release tags

## Rule this plan follows
Nothing is shipped to installations: no binaries, no release assets, no hosted
builds. A release is a **signed git tag**. Each installation finds the tag,
checks its signature against **its own** copy of `release-signers`, and builds
it with **its own** builder. The signed-tag check is the gate for this ticket;
B-4873 later hardens the keys (threshold, offline root, log) on top of it.

## Problem
The platform projects (`ops_center`, `fusebox`, `build_agent`) already deploy
through the reconciler, but someone has to notice a new tag, check its
signature by hand, start the builds and repin each project in the right order.
Nothing checks inside OpsCenter that a platform build came from a signed tag.

## What exists and is reused
- `BuildIntake.record_push/3`: records the desired ref and enqueues a build of
  an exact commit (the builder resets to `source_ref`).
- `version_pinned` on the intent: a ready artifact is not auto-promoted
  (`PromoteIntentOnReadyArtifact`), so a build cannot roll out by itself.
- `FleetControl.repin_project`: the rollout path, with the swap health gates.
- `AgentActionProposal` + Approvals screen: a step held until a human approves.
- `Deploys.RollbackWatch`: repins to the previous ready artifact when a deploy
  regresses inside the soak window.

## Change

### 1. Trust: the installation's signers
- New fleet setting `release_signers` (allowed-signers text, public keys only),
  set from the operator's file by a `Bootstrap` function the install playbook
  calls, so the trusted keys come from the operator's repo, not from the UI.
- Fingerprints shown read-only on the settings page and in `/drift`.
- No signers set → the channel cannot be switched on.

### 2. Discovery: `ReleaseChannel.Poller` (Oban, leader-only, hourly)
- For each platform project with a channel on, list tags of its repo
  (`GitHubClient.list_tags/2`, no token needed for public repos).
- Candidates: `vMAJOR.MINOR.PATCH` (channel `stable`), plus `-rc.N` (channel
  `candidate`). Newest version greater than the project's current tag.
- A release is version V tagged in **all** platform repos (lockstep, as today).
  A version missing in one repo waits.
- Writes a `ReleaseCandidate` row (version, per-repo tag commit, state) so
  every step is visible and audited.

### 3. Build: verify before anything is built
- The poller enqueues one build per platform project through `BuildIntake`
  with `branch = tag`, `source_ref = tag commit`, and `verify_tag = true` plus
  the signers text on the queue row.
- Builder: new first step `verify_source` after clone: `git verify-tag` with
  an allowed-signers file written from the row, and the tag must resolve to
  `source_ref`. Failure fails the build (`unsigned_tag` / `tag_mismatch`), and
  the candidate goes to `rejected` with an alert.
- The artifact records `tag`, `tag_signer` (fingerprint). OpsCenter refuses to
  offer a channel artifact without that record, so an older builder that
  ignores `verify_tag` can never feed the channel.

### 4. Apply: per-installation mode
Setting `release_channel_mode`:
- `notify`: candidate built and verified; mail + visible on Approvals; nothing
  rolls out.
- `approve` (**default**): an `apply_release` proposal; approval starts the
  rollout.
- `auto`: rollout starts by itself, only inside `release_window`
  (weekday/hour ranges, UTC).

A tag message line `Migrations: breaking` forces `approve`, even in `auto`.

Rollout order: `fusebox` → `build_agent` → `ops_center`. Each step is a repin
of the verified artifact; the next step starts only after the previous project
reports converged on every target server. A step that does not converge in
its timeout stops the rollout (candidate `failed`) and alerts.

### 5. Rollback and pause
- Swap health gates already keep the old VM when a new one fails to start.
- RollbackWatch, for a channel-driven deploy that regresses: repins (existing)
  **and** sets the channel to `paused` with the reason, and raises an alert.
- A paused channel does nothing until an operator resumes it.

### 6. Operator controls
Settings page + MCP (`release_channel_status`, `set_release_channel`):
channel `off | stable | candidate`, mode, window, pause/resume. Pinning a
version = channel `off` + `repin_project`, as today.

## Out of scope
P2 rings and health reports, edge channel, minimum-version declarations other
than lockstep, threshold signing and transparency log (B-4873).

## Tests (first)
- Poller: picks newest stable tag; ignores rc on `stable`; waits for a
  version missing in one repo; no signers → no work. GitHub stubbed.
- Builder `verify_source` (ops-center-builder): good signed tag passes;
  unsigned tag, tag signed by an unknown key, and tag not pointing at
  `source_ref` each fail. Uses a throwaway key and a local repo, no network.
- Promotion guard: a channel candidate never uses an artifact without
  `tag_signer`.
- Modes: `notify` creates no repin; `approve` repins only after approval;
  `auto` waits for the window; `Migrations: breaking` forces approval.
- Rollout order and stop-on-failure.
- RollbackWatch pauses the channel and alerts for a channel deploy.

## Acceptance (from the ticket)
- A test install on `stable` picks up a newly signed tag within the poll
  interval, builds it itself and converges (in `auto`, or after approval).
- A deliberately broken release rolls back on its own and the channel pauses.
- An unsigned or wrongly signed tag is never built.

## Repos and order of work
1. ops-center-builder: `verify_source` step + artifact fields (release first,
   because OpsCenter must refuse artifacts without them).
2. ops-center: settings, poller, candidate resource, modes, rollout, rollback
   pause, MCP tools, docs (`docs/upgrading.md`, `docs/release-signing.md`).
3. Install: the bootstrap step that loads the operator's signers file.

## Follow-up found in acceptance (2026-12-21)

The first automatic rollout (v1.1.11) showed that the builder went live on its verified release build **before** the approval.

Cause: the platform builder project uses `rollout_strategy: :drain_when_idle`. For that strategy, `PromoteIntentOnReadyArtifact`, both the DB trigger and the Ash change, auto-promotes every ready artifact even on a pinned intent (B-387).

Fix: that exception no longer applies to `system: true` projects. A platform project's version now moves only by repin or by the release channel's approved rollout.
