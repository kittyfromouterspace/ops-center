# B-5140: projects can track `latest`

## Problem

A project that follows release tags moves to a newer tag only by hand: edit
the tracked tag in the project form, then queue a build. A newer tag built
alone is rolled back by `GitHubHeadPoller`'s drift check. Installs without a
GitHub token (and private repos) have no way to list tags at all.

## Decisions (owner, 2026-12-22)

- `branch: "latest"` follows the newest release tag, release candidates
  included (`vX.Y.Z`, `vX.Y.Z-rc.N`; a final release sorts above its rcs).
- A newer tag is built automatically; the swap waits for a person's approval
  on /approvals.

## Design

- `OpsCenter.ControlPlane.LatestTag`, run every 2 minutes by
  `LatestTagWorker` (Oban cron):
  - **poll**: list the repo's tags with `git ls-remote --tags` (over the
    project's deploy key, the build agent's `DEPLOY_KEY_<SLUG>` binding, with
    GitHub's pinned host keys; https repos without a key). Pick the newest
    release tag. If the intent does not already target its commit: pin the
    intent (`version_pinned`) and queue the build through
    `BuildIntake.record_push(project, commit, tag)`.
  - **hold**: the intent is pinned, so neither the DB promote trigger nor
    `PromoteIntentOnReadyArtifact` moves `desired_version`. For a `latest`
    project the Ash change raises one approval-only `apply_tag` proposal
    ("<slug>: <tag>", artifact hash) instead and rejects an older pending
    one as superseded.
  - **apply**: an `apply_tag` proposal approved by a person (never by
    policy auto-approval) repins the intent to its artifact and is marked
    executed. A rejection leaves the running version; the intent already
    targets that commit, so the tag is not queued again.
- `GitHubHeadPoller` skips `latest` projects (no drift re-push).
- Platform (system) projects and `drain_when_idle` projects never track
  `latest` (refused with a log line): their versions move by other rules.
- The control-plane VM gains `git` and `openssh-client` (`packages`).
- Switching a project from `latest` back to a fixed ref leaves its intent
  pinned: unpin it after the change (documented).

## Tests (first)

`test/ops_center/control_plane/latest_tag_test.exs`: newest-tag order incl.
rc; ls-remote parsing (annotated tags peel to the commit); poll queues one
build and pins; a second poll queues nothing; non-latest, system and
drain_when_idle projects are left alone; a ready artifact raises one
proposal and does not promote; a newer one supersedes; approval by a person
repins and marks executed; policy approval, pending and rejected do nothing.
Policy: `apply_tag` is approval-only.

## Docs

Playbook 07 (adding projects), `docs/upgrading.md` Unreleased.
