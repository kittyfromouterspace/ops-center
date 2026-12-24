# B-54: the Agents add-on borrows OpsCenter's GitHub App, one narrow token at a time

The Agents add-on posts commit statuses, pushes branches and opens pull
requests. Today it needs a GitHub App of its own (`AGENT_GITHUB_APP_*`) or a
personal token. OpsCenter already is a GitHub App (B-5293/B-5294) and mints
installation tokens from the key in its vault. The add-on asks OpsCenter
instead, and OpsCenter never hands out more than one call needs.

## The endpoint

`POST /api/internal/github-token` with `{"repo": "owner/name",
"permissions": {"statuses": "write", ...}}` returns `{"token", "expires_at"}`
(`Cache-Control: no-store`).

- **Auth:** only a `:github_token_minter` capability grant carrying
  `:mint_github_token`. The shared internal bearer and every other grant are
  refused (403). The grant reaches a project's env as
  `OPS_CENTER_GITHUB_TOKEN_GRANT` when the project opts in with
  `"GITHUB_TOKEN_MINT" => "enabled"`, the same way `SSH_CERT_MINT` works.
- **Narrow:** each token covers one repository and only the permissions
  asked for, from an allowlist (`contents`, `pull_requests`, `statuses`,
  `metadata`; `read` or `write`). GitHub's `repositories` and `permissions`
  fields on `POST /app/installations/{id}/access_tokens` enforce it, so the
  token can't do more even if leaked. The repo's owner must be the
  installation's account, and the repo must be one some project uses
  (`Project.repo`, normalised like B-24's `GitHubClient.owner_repo/1`), so a
  holder can't reach repos OpsCenter doesn't manage even when the App is
  installed on "All repositories". `metadata` is read only (GitHub's own
  rule). Never an unrestricted installation token.
- **App mode only:** an OAuth token can't be narrowed, so OAuth mode answers
  409 `not_app_mode`.
- **Logged:** who asked (the grant's subject), the repo and the permissions.
  Never the token.
- Tokens are cached per (repo, permissions) until five minutes before they
  expire, in `:persistent_term`. Each new key costs a global GC; that is fine
  for repos × permission sets refreshed hourly. If the add-on ever mints per
  job, move the cache to ETS.

## Not in this PR

- The App manifest asks for the add-on's permissions only when the Agents
  add-on is enabled, plus an "update permissions" step for an existing App
  (the installation owner accepts once in GitHub) and the upgrading.md note.
  Until then a request for a permission the App lacks fails at GitHub (502,
  logged), and the add-on uses its fallbacks.
- The add-on side (`Jobs.GitHubApp` asks OpsCenter when mounted; its own App
  and the personal token stay as fallbacks).

## Tests

- `test/ops_center/infrastructure/github_token_scoped_test.exs`: the mint
  request carries the one repository and the permissions; owner, allowlist,
  level and empty checks; OAuth mode refused; per-scope cache.
- `test/ops_center_web/controllers/api/github_token_controller_test.exs`:
  shared bearer and other grants refused; a minter grant gets the token;
  the log names subject, repo and permissions and never the token; 400 and
  409 cases.
- `test/ops_center/control_plane/env_builder_grant_auth_test.exs`: the
  opt-in delivers a stable `github_token_minter` grant; without it, none.
