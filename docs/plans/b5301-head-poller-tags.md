# B-5301: the head poller skips projects pinned to a release tag

## Problem

The release channel's rollout pins the platform projects (fusebox,
build_agent, ops_center) by setting their `branch` to the release tag
(`Rollout.ensure_pinned/4` → `Project :adopt_as_system`, e.g. `v1.1.37`).
`GitHubHeadPoller` treats every `branch` as a branch and asks GitHub for
`refs/heads/v1.1.37`, which does not exist. Every release-channel install
therefore logs `checked N project(s), 3 failed` every 5 minutes, which hides
real failures and writes errors into `project_git_state`.

## Change

`load_projects/0` already skips `LatestTag.ref()` (B-5140). It now also skips
a project whose `branch` is a release tag **and** that is a system project,
which is exactly what the release channel's pin produces. The tag form comes
from `ReleaseChannel.Versions.parse/1`, the channel's own definition
(`vMAJOR.MINOR.PATCH[-rc.N]`), so the two cannot drift apart. An app project
on a branch that happens to look like a version is still polled.

## Tests first

`github_head_poller_tags_test.exs`:
- a system project on `v1.2.3` is not polled, and the log reports 0 failed;
- a project on `main` is still polled;
- a non-system project whose branch looks like `v1.2.3` is still polled.

## Decisions during the build

- The signal is `system: true` plus the channel's own tag form
  (`Versions.parse/1`), filtered after the read in `release_pinned?/1`
  rather than as an Ash filter, so the tag definition stays in one module.
  The project row has no separate "pinned by the channel" flag;
  `:adopt_as_system` (the action the pin uses) is what sets `system`.
- The log line's count now leaves the skipped projects out ("checked 1
  project(s)"), so a clean run on a release-channel install reads
  `0 failed` and logs at info.
