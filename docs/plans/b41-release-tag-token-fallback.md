# B-41: the release channel survives a rejected GitHub token

## Problem
The release channel lists and peels platform tags through GitHub's REST API.
When a GitHub token is stored (service `github`, key `access_token`) every
request carries it. On 2026-12-24 GitHub stopped accepting that token: every
call answered 401, the poller halted at the first project
("listing tags of fusebox: {:http, 401}"), and a signed, verified release
(v1.1.36) never reached /approvals. Nothing alerted; the only trace was the
channel's `last_error`.

The platform repos are public. The token is only there for the rate limit.

## Change
1. `TagSource.GitHub`: a request sent with the stored token that gets **401**
   is retried once **without** it. Any other status, and a 401 without a
   token, stay errors as before.
2. On that fallback a warning alert is raised: new event rule
   `Monitoring.Rules.GithubTokenRejected` (scope `github/access_token`,
   notify tier). It is submitted through `AlertManager.submit_findings/1` and
   re-raised on every check while the token stays bad; an event TTL of 1 h
   lets it age out once the token works again (no resolve logic, kept out of
   `Monitoring.Registry`, like `CloudflareRangesRefresh`).
3. Runbook `infrastructure/runbooks/github-token-rejected.md`: reconnect
   GitHub in OpsCenter; what else uses the token.

## Tests (first)
- `test/ops_center/release_channel/tag_source_test.exs` with a `Req.Test`
  stub through `:release_tag_req_options`:
  - 200 with token: one call, no alert;
  - 401 with token, 200 without: result returned, exactly one alert callback;
  - 401 without token: `{:error, {:http, 401}}`, no retry;
  - 401 with token and 401 without: error, alert raised;
  - 404 with token: error, no retry, no alert.
- The finding: rule, severity, scope, a message with no token in it.

## Not in scope
Refreshing the token itself (the GitHub connection). The alert says to reconnect.
