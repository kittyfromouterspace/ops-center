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
- A failed reseal (a read, rebuild or write error, a crash, or the 30 s
  timeout) is now an error, logged at `error`, and `apply_config` stops before
  the restart RPC. Restarting would boot the VM on stale secrets while
  reporting success. The Loop retries and the failure shows as drift. Before,
  a failed reseal logged a warning and `apply_config` restarted the VM anyway.
- Behaviour change (review): the reseal now commits before `apply_config`'s
  outcome is known. If the RPC then fails or the health gate restores the old
  env file, the token row already holds the new bundle. The VM keeps running
  on the old env until its next restart, which boots it with the new bundle
  and the old env file. The desired state is the new config and the Loop keeps
  retrying it, so this is accepted. A failed health gate now rolls back the
  env file only, not the bundle.
- No self-deadlock: in `apply_config` the reseal is the first step. The
  dispatch before it takes only a transaction-scoped advisory lock and locks
  no `vm_boot_tokens` row. `ensure_restart_token` runs after it.
- `GitHubProvisioner` activates an existing inactive `DEPLOY_KEY_<SLUG>`
  binding that points at `<slug>/deploy_ssh_key`. A binding pointing elsewhere
  is still only reported.

## Tests first

- `secrets_reseal_commit_test.exs` and `fusebox_test.exs`: a reseal that
  fails returns `{:error, {:reseal_failed, _}}` at `error` level, and
  `apply_config` returns it before any RPC.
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
