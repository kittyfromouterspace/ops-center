# B-5295: push events through the GitHub App's webhook

Epic B-5292. Phase 3 of 4. Builds on B-5293 and B-5294.

## Why

The GitHub App registered by B-5294 has one webhook for every repository it
is installed on, pointed at `/api/webhooks/github` and signed with the app's
webhook secret (`github/app_webhook_secret`). OpsCenter still creates a
webhook per repository, with a per-project secret, which needs the
`repository_hooks` permission and a repair path (B-24) when a hook drifts.

## What

1. `VerifyGitHubWebhook` accepts a delivery signed with the app's webhook
   secret (after the global secrets, before the per-project lookup), and marks
   the connection `:github_app_delivery`. The push is then handled by the same
   controller code, which finds the project from the repository.
2. The controller acknowledges `installation` and `installation_repositories`
   events. When GitHub reports that this app's installation was deleted (or
   suspended), the stored installation id is forgotten and
   `github_token_rejected` is raised (source `installation`), so OpsCenter
   says so instead of failing token mints later.
3. With the app installed and its webhook secret stored,
   `GitHubProvisioner.setup/2` no longer creates a per-repository webhook
   unless asked (`webhook: true`): the result says `webhook: :app`. Deploy
   keys are unchanged. Existing per-repo hooks keep working and are never
   deleted automatically. `setup_github`'s `webhook` argument becomes
   "default: per-repo hook unless the GitHub App delivers pushes".

A duplicate delivery is harmless: `BuildIntake.record_push/3` upserts the
intent for the same commit and the build queue deduplicates by source ref.

## Tests first

- Plug: a delivery signed with the app secret passes and is marked; a wrong
  signature is still refused; no app secret stored means today's behaviour.
- Controller: an app-signed push for a known repo records the intent; an
  unknown repo is ignored with 200; `installation` deleted for this app's
  installation forgets it and raises the alert; for another installation it
  changes nothing.
- Provisioner: in app mode setup reports `webhook: :app` and makes no hook
  request; `webhook: true` still creates one.

## Decisions during the build

- "The app delivers pushes" means the app's webhook secret and its
  installation id are both stored (`GitHubApp.delivers_pushes?/0`); it needs
  no token, so the decision costs no GitHub request.
- An explicit `webhook:` choice always wins: `webhook: false` still reports
  `:skipped`, `webhook: true` still makes the hook. Only the default changes
  to `:app`. `setup_github`'s `webhook` argument lost its `default: true` so
  that the default can be decided by `setup/2`; its summary reads "delivered
  by the GitHub App (no per-repo hook)".
- `installation` with `deleted` or `suspend` for the stored installation
  forgets it and raises `github_token_rejected` with source `installation`.
  `unsuspend`, `new_permissions_accepted` and `installation_repositories` are
  acknowledged only; a reinstall is adopted through Settings or the setup
  redirect.
