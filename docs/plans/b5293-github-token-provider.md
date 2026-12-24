# B-5293: one GitHub token provider (installation token, OAuth fallback) and loud rejection

Epic B-5292 (GitHub App installation tokens). Phase 1 of 4.

## Why

OpsCenter's GitHub access is one OAuth user token, `github/access_token`,
stored when an admin connects. It belongs to that person. A classic OAuth App
token carries `repo` scope (every repo the person can reach) and never expires;
a GitHub App user token expires after 8 hours unless the app opts out, and
OpsCenter keeps only `access_token`, so nothing renews it. Every caller reads
the secret itself, and most of them fail silently when GitHub refuses it: the
head poller stores the error per project and still logs success, new-project
setup goes on without a deploy key, and Settings says "Connected" because
`github_connected?` only checks that a token is stored.

A GitHub App installation token belongs to the app's installation on an org,
not to a person. It is minted on demand from the app's private key and lives
one hour.

## What

1. `OpsCenter.Infrastructure.GitHubToken`, the one place a caller gets a token:
   - **app mode** when the vault holds `github/app_id`, `github/app_private_key`
     and `github/app_installation_id`: sign an RS256 JWT with `:public_key`
     (`iat` now-60 s, `exp` now+9 min, `iss` app id), `POST
     /app/installations/{id}/access_tokens`, cache the token per node until
     5 minutes before its `expires_at`. Concurrent minting on several nodes is
     harmless (no single-use refresh token).
   - **oauth mode** otherwise, when `github/access_token` is stored (today's
     behaviour, unchanged).
   - `{:error, :not_connected}` when neither is there.
   - When app mode is configured but minting fails, the OAuth token is used if
     one is stored, and the failure is raised as an alert either way.
2. Every reader of `github/access_token` goes through it: the release channel
   TagSource, the head poller, and the provisioner (setup, provision,
   deprovision, coding-agent write access).
3. Rejection: `GitHubToken.rejected(source)` drops the cached token and submits
   `GithubTokenRejected` with the source and the mode in its metadata (never a
   token). Callers:
   - TagSource on a 401 (keeps B-41's retry without a token);
   - the head poller when every polled project answers 401; it now logs
     `checked N project(s), M failed`;
   - the provisioner when a step answers 401: `setup/2` returns
     `{:error, :github_token_rejected}`, and `setup_github` says to reconnect;
   - a failed mint (app mode).
4. Settings: `github_connected?` means "a credential is stored". New
   `GitHubToken.status/0` (cached 5 minutes) checks the credential with one
   cheap call (`GET /user` in oauth mode, `GET /installation/repositories?per_page=1`
   in app mode) and Settings shows "via GitHub App" or "Connected as X", plus
   "GitHub refuses the token: reconnect" when it fails.
5. The OAuth exchange logs a warning when GitHub returns `expires_in`: the
   token will expire and OpsCenter cannot renew it. The value is logged, never
   the token.

Phase 2 (B-5294) writes the app secrets from a manifest flow; until then they
can only be set by hand, so app mode is dormant on existing installs.

## Tests first

- `test/ops_center/infrastructure/github_token_test.exs`: JWT header and
  claims, signature verifies with the public key; mint, cache, re-mint near
  expiry; credential change invalidates the cache; OAuth fallback; not
  connected; mint failure raises the finding and falls back; `rejected/1`
  drops the cache; status in both modes.
- Head poller: all-401 raises one finding and the log counts failures.
- Provisioner setup: a 401 from the first GitHub call returns
  `:github_token_rejected` and raises the finding.
- TagSource: token comes from the provider; 401 path unchanged.
- GitHubClient: `expires_in` in the exchange logs the warning, not the token.
- Settings: "via GitHub App" and "refuses the token" render.

## Out of scope

Manifest creation and the installation callback (B-5294), the app webhook
(B-5295), rollout and docs (B-5296).

## Decisions during the build

- The JWT is signed with OTP's `:public_key` (PKCS#1 or PKCS#8 PEM). No new
  dependency.
- `iss` is the app id as an integer when it is numeric; a client id (`Iv…`)
  is sent as a string, which GitHub also accepts.
- The cached installation token is keyed by a hash of app id, installation id
  and key, so storing new credentials drops it without a restart.
- A malformed private key is reported as `{:bad_private_key, ExceptionModule}`;
  the key never reaches a log, a finding or an error reason.
- The head poller logs `checked N project(s), M failed` at warning level when
  M > 0, and at info otherwise. The alert fires only when every project
  answered 401 (one repo the credential cannot see is not a dead token).
- `setup/2` maps a 401 from any GitHub step to `:github_token_rejected`; other
  step errors are unchanged. `deprovision` and the coding-agent write-key task
  keep their behaviour (best effort and console output); they get their token
  from the provider.
- *Disconnect GitHub* still removes only the OAuth token and username. Removing
  app credentials belongs with the app setup screen (B-5294).
- The OAuth callback drops the cached token and status, so a reconnect shows
  at once.
- The runbook `github-token-rejected.md` lists the new sources and modes.
