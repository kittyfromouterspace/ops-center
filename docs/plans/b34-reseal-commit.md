# The apply_config reseal must commit before the VM restarts (B-34)

## Problem

A `:bundle` binding change (`set_secret`, `set_binding`, `setup_github`) makes
the reconciler run `apply_config` for the bound project. Before its RPC,
`Actuators.Fusebox` reseals the VM's delivery token from the current bindings
(`Secrets.reseal_for_replica`). The RPC then restarts the app in place, and the
app re-fetches its bundle with the same token.

Both steps run inside `Reconciler.Dispatch`'s advisory-lock transaction, which
wraps the whole actuation. The restarted VM fetches its bundle a few seconds
later through any ops_center node, while that transaction is still open, so it
reads the old sealed bundle. The new one commits only when the dispatch ends.
A key rotation therefore reaches the VM only at its next restart. This is the
failure B-16 fixed for the boot-token insert.

Seen in production:

- A new deploy key reached the build agent only after a recycle.
- A binding was added; the build agent restarted without it and cloned with
  the bare URL.

A second gap: `GitHubProvisioner.setup` stores `<slug>/deploy_ssh_key` but
leaves an existing inactive (staged) build-agent binding for it inactive.

## Change

- `Secrets.reseal_for_replica/4` runs its read and reseal through
  `Secrets.outside_transaction/1`, the B-16 helper. Inside a transaction, the
  reseal then commits in its own process before `apply_config`'s RPC goes out.
  Outside a transaction it runs inline, as before. Every caller gets this, not
  only the Fusebox actuator.
- The reseal log line says where the write ran (`own_txn=true|false`). An
  operator can then tell from the logs whether a restart could have read a
  stale bundle.
- A timeout or crash is logged and returns `:ok`, as before: the reseal is
  best-effort and never blocks `apply_config`.
- `GitHubProvisioner` activates an existing inactive `DEPLOY_KEY_<SLUG>`
  binding that points at `<slug>/deploy_ssh_key`. A binding pointing elsewhere
  is still only reported.

## Tests first

- `secrets_commit_test.exs`:
  - With own transactions on and a shared sandbox, a reseal called inside
    `Repo.transaction` runs outside it (`own_txn=true` in the log), and the
    row holds the new bundle.
  - With own transactions off (the test default), the reseal runs inline.
- `github_provisioner_setup_test.exs`: an inactive binding to the project's
  key is active after `setup/2`, and the result reports it.

## Rollout

- Ships in the next release.
- Until then, after a `:bundle` change, recycle the bound VM once the dispatch
  has finished (`recycle_vm`). The recycle mints a fresh token, and its insert
  already commits on its own (B-16).
