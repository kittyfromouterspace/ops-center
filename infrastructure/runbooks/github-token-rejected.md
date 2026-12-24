# GitHub Token Rejected

## Symptom

A `github_token_rejected` alert, at **notify** tier, scope
`github/access_token`. GitHub answered 401 to a request sent with OpsCenter's
GitHub credential. The finding's metadata says which caller saw it
(`source`) and how OpsCenter reaches GitHub (`mode`):

- `mode: oauth`: the stored user token (vault service `github`, key
  `access_token`);
- `mode: app`: an installation token minted from the GitHub App's private key
  (`github/app_id`, `github/app_private_key`, `github/app_installation_id`).

Sources (B-5293): `release_channel` (every 10 minutes), `head_poller` (every
project refused in one run), `provisioner` (project setup), `settings` (the
GitHub tab's check) and `token_mint` (an installation token could not be
minted; OpsCenter falls back to the OAuth token if one is stored).

The release channel's tag check runs every 10 minutes. Since
B-41 that check retries without the token, because the platform repos are
public, so new releases still show up. Before B-41 a refused token stopped
release discovery entirely: the channel's `last_error` read
`listing tags of <project>: {:http, 401}` and no release reached /approvals.

The alert is re-raised on every check while the token is refused and ages out
an hour after it works again.

## Likely Causes

- The GitHub connection was revoked on GitHub (the OAuth app's access was
  removed, or the authorising user lost access to the organisation).
- The token expired: a GitHub App with user-token expiry on gives 8-hour user
  tokens that OpsCenter cannot renew. OpsCenter logs a warning at connect time
  when GitHub returns an expiring token.
- The token was rotated on GitHub but not in OpsCenter.
- `token_mint`: the app's private key was deleted or replaced on GitHub, the
  app id is wrong, or the app was uninstalled from the organisation.

## Fix

1. Reconnect GitHub in OpsCenter (Settings → GitHub). Only the owner can
   authorise it. Do not paste a token anywhere else. For an expiring GitHub App
   user token, first turn off user-token expiry in the app's settings on
   GitHub, or move to installation tokens. For `token_mint`, check the app's
   installation and key on GitHub and store a new key from Settings.
2. Trigger a release check (`check_release_channel` over MCP, or wait up to
   10 minutes) and confirm `last_error` is empty.
3. The alert ages out within an hour.

## What else uses the token

Everything that gets its token from `GitHubToken.get/0`: the release channel,
the head poller (lost-webhook detection), deploy-key and webhook setup. Those
fail until the credential works again; the release channel is the only caller
that falls back (to anonymous requests).
