# GitHub setup for an existing project (B-24)

## Goal

Through the connected GitHub account (the OAuth app, scope `repo`), OpsCenter
creates and rotates a project's read-only deploy key and its push webhook, for
existing projects as well as new ones. Builds keep cloning over SSH with a
per-repo key, and the OAuth token never leaves OpsCenter.

## What is wrong today

- `GitHubProvisioner.provision/1` passes `project.repo` to the GitHub API as
  if it were `owner/repo`. For `git@github.com:org/repo.git` or
  `https://github.com/org/repo` the request path is invalid.
- It runs only inside the first provisioning. No action re-runs it, although
  its log message says to "retry from project page".
- It is not safe to re-run:
  - each run adds another key;
  - a 422 is stored as key id 0;
  - a webhook that already exists keeps its old secret while OpsCenter stores
    a new one, so every later delivery fails signature verification;
  - an earlier OpsCenter-managed key is never removed.

## Change

`GitHubClient`:
- `owner_repo/1` returns `{:ok, "owner/repo"}` for the ssh, ssh:// and https
  forms on github.com, and `:error` for anything else;
- `list_webhooks/2` and `update_webhook/5`;
- every request takes `Application.get_env(:ops_center, :github_http_opts, [])`
  (the `Req.Test` plug in tests);
- deploy keys and hooks are listed with `per_page=100`.

`GitHubProvisioner.setup(project, opts)`, which can be run again safely:

- **Deploy key**, titled `OpsCenter deploy (<slug>)`:
  - kept when the stored `deploy_ssh_key` exists and a key with that title is
    on the repo;
  - otherwise a new read-only key is added, then the private key and its id
    are stored;
  - when there is no stored key, same-title keys are orphans and are removed
    first.
  - `rotate_key: true` adds a new key and keeps the previous managed ones, so
    the build agent can reload first. `prune_previous: true` removes managed
    keys other than the stored id.
  - Keys with other titles (keys added by hand) are only reported, never
    removed.
- **Webhook** (`webhook: true` by default):
  - kept when OpsCenter has a stored secret and a hook with OpsCenter's URL is
    on the repo;
  - when the hook exists but there is no stored secret, or on `rotate_key`,
    its config is updated with a new secret first, then the secret is stored;
  - otherwise a hook is created.
- **Build agent:** the `DEPLOY_KEY_<SLUG>` binding is created when absent.
  The result says if it points elsewhere.
- **Result:** a map of what was kept, created or removed.
- **Errors:** `{:error, :github_not_connected}` without a token;
  `{:error, {:not_github, repo}}` for another host.

`provision/1` (first provisioning) calls `setup/2` and keeps its return shape.

After review:

- A failed vault write returns `{:error, {:store_secrets, reason}}` and is
  never reported as "created" or "updated". The next run removes the unstored
  key as an orphan; `rotate_key` lines a hook up again.
- `rotate_key` together with `prune_previous` is refused, because the build
  agent needs the new key first.
- **Hooks:** a kept hook that is inactive, or doesn't include push, is
  updated. Extra hooks for OpsCenter's URL are reported, and removed with
  `prune_previous`.
- **Deliveries:** `VerifyGitHubWebhook` and `GitHubWebhookController` find the
  project through `GitHubProvisioner.project_for_repo/1`. It matches a git@ or
  https repo by owner/repo, case-insensitively, then falls back to slug ==
  repo name. Before this, a project whose slug differs from the repo name
  never matched, and its deliveries got 401.
- `deprovision/1` uses owner/repo and removes every OpsCenter-titled key.

The new admin MCP tool `setup_github` (FleetControl action) takes `project`,
`rotate_key`, `prune_previous` and `webhook`, and returns a readable summary.
It is listed with the other admin-gated FleetControl tools.

## Tests first

`test/ops_center/infrastructure/github_provisioner_setup_test.exs` uses a
stubbed GitHub that keeps state:

- `owner_repo/1` for each URL form;
- first run: key and hook created, secrets stored, binding created, requests
  addressed to `/repos/owner/repo`;
- second run: no write to GitHub, secrets unchanged;
- an existing hook without a stored secret is updated with the stored secret;
- `rotate_key` keeps the old managed key; `prune_previous` removes it but
  never a key added by hand;
- not connected, and a non-GitHub repo.

`fleet_control_test.exs`: `setup_github` is admin-only and summarises the
result.

## Rollout on an install (after release)

1. Connect GitHub under Settings with an account that is admin on the repo.
2. `setup_github(project: "<slug>")`. A new key is added and the build agent
   reloads with it. The webhook is created for the project's branch.
3. Build the project and check that the clone used the new key.
4. Remove keys added by hand from the repo; the result lists them.
