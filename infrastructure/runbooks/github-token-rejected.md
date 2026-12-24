# GitHub Token Rejected

## Symptom

A `github_token_rejected` alert, at **notify** tier, scope
`github/access_token`. GitHub answered 401 to a request sent with the GitHub
token OpsCenter has stored (vault service `github`, key `access_token`).

It is raised by the release channel's tag check (every 10 minutes). Since
B-41 that check retries without the token, because the platform repos are
public, so new releases still show up. Before B-41 a refused token stopped
release discovery entirely: the channel's `last_error` read
`listing tags of <project>: {:http, 401}` and no release reached /approvals.

The alert is re-raised on every check while the token is refused and ages out
an hour after it works again.

## Likely Causes

- The GitHub connection was revoked on GitHub (the OAuth app's access was
  removed, or the authorising user lost access to the organisation).
- The token expired (GitHub App user tokens expire unless refreshed).
- The token was rotated on GitHub but not in OpsCenter.

## Fix

1. Reconnect GitHub in OpsCenter (Settings → GitHub). Only the owner can
   authorise it. Do not paste a token anywhere else.
2. Trigger a release check (`check_release_channel` over MCP, or wait up to
   10 minutes) and confirm `last_error` is empty.
3. The alert ages out within an hour.

## What else uses the token

Anything that reads the stored `github/access_token`: deploy-key management,
webhook setup and private-repo access. Those fail until the token is
reconnected; the release channel is the only caller that falls back.
