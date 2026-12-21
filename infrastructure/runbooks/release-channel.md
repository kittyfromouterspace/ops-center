# Release channel (self-update from signed tags)

B-4874. OpsCenter can follow the platform's signed release tags and update
itself, the builder and the host agent. **Nothing is shipped.** A release is a
signed git tag. Your installation finds it, your builder checks the signature
against **your** copy of `release-signers` and builds it, and your reconciler
rolls it out.

Read it with `release_channel_status` (MCP). Change it with
`set_release_channel` and `resume_release_channel` (admin).

## Turn it on

1. Keep your own copy of `release-signers` (see `docs/release-signing.md`) in
   your management repo, and compare its fingerprint when you first copy it.
2. Load it into OpsCenter with the install playbook:

   ```sh
   ansible-playbook -i <inventory> playbooks/register-platform.yml \
     -e release_signers_file=/path/to/your/release-signers
   ```

   It prints principals and fingerprints. The web UI cannot change the keys.
   Run it again to rotate them.
3. Make sure the builder runs a release that has `verify_source` (this release
   or later).
4. `set_release_channel channel=stable` (mode stays `approve` unless you set
   it).

## What happens

Every 2 minutes `ReleaseChannel.Worker` runs. At most every 10 minutes it lists
the tags of the three platform repos. Right after a release is tagged,
`check_release_channel` (admin) looks at once and says what it found and when
the next automatic check is due. A version counts only when every repo
has it and it is newer than the tag the `ops_center` project tracks. `stable`
takes `vX.Y.Z`; `candidate` also takes `vX.Y.Z-rc.N`.

A found version goes through these states (`release_channel_status` shows
them, with events):

| State | Meaning |
|---|---|
| `discovered` | Found. Next tick queues one build per project with `verify_tag`. |
| `building` | The builder fetches the tag from origin and refuses it unless it is an SSH-signed annotated tag, `git verify-tag` accepts it against your signers, and it names the commit being built. |
| `ready` | Every project has a ready artifact that records the tag and signer. |
| `awaiting_approval` | An `apply_release` proposal is on the Approvals screen. Only a person can approve it. |
| `rolling_out` | Repins `fusebox`, then `build_agent`, then `ops_center`. Each starts after the previous one converged on every replica server (same hash, health ok, heartbeat < 5 min). |
| `done` | Every project converged. |

By mode, a `ready` release:
- `notify`: files an info finding and stays `ready`;
- `approve` (default): raises the approval;
- `auto`: starts inside the window (`window_days`, `window_start_hour` to
  `window_end_hour`, UTC).

A tag that says `Migrations: breaking` always needs approval.

The `ops_center` step replaces the VM that runs the rollout. The state is on
the release row, so the new control plane finishes the step.

## When it stops

Each stop files a finding, and the release ends in one of these states:

| End state | Cause | Channel |
|---|---|---|
| `rejected` | A build was refused for its tag (unsigned, unknown key, wrong commit), the signer's key was removed from your signers before the rollout, or a person rejected the approval. | Paused, except on a rejected approval. |
| `failed` | A build failed, built without verification (builder too old), or took more than 3 h after it was queued. Or a rollout step did not converge in 45 min, a project was repinned by someone else during its step (the release never undoes that), or the channel was switched off mid-rollout. | Paused on a rollout step that did not converge or was repinned. |
| `rolled_back` | RollbackWatch repinned a project away from the release's artifact after a regression. | Paused. |
| `superseded` | A newer release was found before this one started rolling out. | Unchanged. |

A paused channel starts nothing new, and an approval waits until it is
resumed. While a release is rolling out, no newer release is looked for. A
build of the same commit that is already queued without the tag (a push, an
rc on the same commit) is waited for and then built again with verification.

## Recover

1. `release_channel_status`: the pause reason and the release's events say
   what happened.
2. A refused tag: check the tag on the repo (`git verify-tag` with your
   signers file). Never add a key to make a tag pass. Ask the maintainers.
3. A step that did not converge: `deployment_status` for that project. The
   previous projects already run the new release. Either fix and let the
   reconciler converge, or repin them back with `repin_project` (the previous
   artifacts are still `ready`).
4. A rollback: the regression's finding names the evidence.
5. `resume_release_channel` when understood. If the newest release `failed`,
   it is tried again from the start. A `rolled_back` or `rejected` release is
   not retried: wait for a newer tag, or repin by hand.

To hold a version, set the channel `off`: an open release stays where it is,
and a rollout in progress stops. Pinning by hand (`repin_project`) works as
before; during a rollout step it stops the release.

RollbackWatch never rolls a project back onto an artifact of a release that
did not roll out (one waiting for approval, in notify mode, or superseded).
