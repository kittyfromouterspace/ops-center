# B-54: the GitHub App asks for what the Agents add-on needs

## Why

B-54's token endpoint (#149) hands the Agents add-on narrow tokens minted
from OpsCenter's own GitHub App: contents, pull_requests and statuses at
read or write. The App's manifest today asks GitHub for contents **read**
only, and nothing for pull requests or statuses. So every write token the
add-on asks for is refused at GitHub (`mint_failed`), and the add-on can't
post `ops-center/quality-gate` or push a branch with it.

## What changes

1. **Permissions depend on the add-on.** `GitHubApp.permissions/1` builds
   the set: today's base (contents read, metadata read, administration write,
   repository_hooks write, issues write), plus contents write, pull_requests
   write, statuses write and checks read (the agent reads check runs as merge
   evidence; `checks: read` joins the token endpoint's allowlist) when the
   Agents add-on is enabled
   (`OpsCenter.Addons.list/0` has `agents`). `manifest/2` uses it, so a
   new App registered with the add-on on asks for everything at once. An
   install without the add-on keeps exactly today's least-privilege
   manifest.
2. **Existing Apps: see what's missing.** GitHub has no API to change an
   App's permissions; its owner edits them on GitHub, and the installation's
   owner then accepts them. `GitHubApp.permission_status/0` reads both sides
   with the App's JWT: `GET /app` (what the App asks for) and
   `GET /app/installations/:id` (what the installation granted). It returns:
   - `:ok`: nothing missing;
   - `{:update_app, missing, url}`: the App doesn't ask for something yet;
     `url` is the App's permissions page (organisation or user owned, from
     `GET /app`'s owner type);
   - `{:accept, missing, url}`: the App asks, but the installation hasn't
     accepted; `url` is the installation's page;
   - `{:error, reason}`: GitHub unreachable or no App.
   Levels compare none < read < write; more than wanted counts as granted.
3. **Settings shows it.** The GitHub App panel gets a "Permissions" field:
   the missing permissions and a link to the step that fixes them. It's
   read when the page mounts (connected) and on "Refresh". No secret, no
   token on the page.
4. **The token endpoint says why.** Before minting, `GitHubToken.scoped/2`
   compares the asked permissions with what the installation granted
   (cached with the installation token's fingerprint). A permission the
   installation doesn't have is 409 `permission_not_granted` naming it,
   instead of a 502 `mint_failed` from GitHub.
5. **Docs.** `docs/github-app.md` "What the app may do" lists the add-on
   permissions; `docs/upgrading.md` gets a "Next release" note: with the
   Agents add-on, an existing App's owner adds the three permissions on
   GitHub and accepts them on the installation; Settings shows the steps.

## Not here

- The agent side (`Jobs.GitHubApp.token/0` asking core): next PR, in
  ops-center-agent.
- An alert for missing permissions: Settings is enough until an add-on
  depends on it in production.

## Tests first

- `permissions/1` with and without the add-on; `manifest/2` carries it.
- `permission_status/0`: all granted; App lacks one (org-owned and
  user-owned URLs); installation hasn't accepted; more than wanted; GitHub
  error.
- Settings renders the missing permissions and the link.
- Token endpoint: a permission the installation lacks is 409
  `permission_not_granted`, and nothing is minted.
