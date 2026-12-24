# B-5294: create the GitHub App from a manifest and adopt its installation

Epic B-5292. Phase 2 of 4. Builds on B-5293 (`GitHubToken`, app mode).

## Why

App mode (B-5293) needs `github/app_id`, `github/app_private_key` and
`github/app_installation_id` in the vault. Copying a private key by hand is
exactly what the platform avoids. GitHub can register an app from a manifest:
the browser posts the manifest to GitHub, an admin confirms there, GitHub
redirects back with a one-time code, and the server swaps that code for the
app's id, client id and secret, webhook secret and private key. Every
installation can repeat it without touching a secret.

## What

1. `OpsCenter.Infrastructure.GitHubApp`:
   - `manifest(base_url, name)`: private app, least privilege
     (contents read, metadata read, administration write, repository hooks
     write, issues write), push events to `/api/webhooks/github`,
     `redirect_url` `/auth/github/app/created`, `setup_url`
     `/auth/github/app/installed`.
   - `new_app_url(org)`: the org's or the user's "new app" page. The org login
     is validated.
   - `convert(code)`: `POST /app-manifests/{code}/conversions`, then store the
     credentials in the vault (service `github`). Nothing secret is logged.
   - `adopt_installation(id_or_nil)`: list `/app/installations` with the app's
     JWT and store the one that matches (or the only one). An installation of
     another app can never be stored, so the callback cannot be pointed at a
     foreign installation.
   - `info/0` (slug, owner, installed account) and `remove/0` (forget the app
     credentials; deleting the app on GitHub stays a person's job).
2. `GitHubAppController` under `/auth/github/app`, browser pipeline, admin only:
   - `new`: seeds a one-time state in the session and renders a page whose
     button posts the manifest to GitHub. Only this page widens the CSP
     `form-action` to `https://github.com`; no script is needed.
   - `created`: validates and consumes the state (constant time, ten minutes),
     converts the code, then redirects to the app's install page.
   - `installed`: adopts the installation GitHub names.
3. Settings → GitHub: a form (org login, app name) that starts `new`; once an
   app exists, its slug, owner and installation, a *Check installation* button
   (for an install done by an org owner who is not signed in to OpsCenter) and
   *Remove GitHub App credentials*.

## Tests first

- `GitHubApp`: manifest shape and URLs; org validation; conversion stores the
  six values and logs no secret; adopt picks the matching installation,
  refuses an id not in the list, takes the only one when no id is given.
- Controller: non-admin refused on all three; missing, mismatched and replayed
  state refused; `new` widens `form-action` only there; `created` redirects
  to the install page; `installed` stores the installation.
- Settings: the form renders; app info and the buttons render once an app is
  stored; remove clears the credentials.

## Out of scope

The webhook (B-5295), docs and rollout (B-5296).

## Decisions during the build

- The app webhook is the existing `/api/webhooks/github` endpoint, not a new
  one: B-5295 teaches its signature plug the app's webhook secret, so a push
  is handled by the same code whether it came from a per-repo hook or the app.
- The manifest page is a plain controller response with a button, not an
  auto-submitting script: the CSP stays `script-src 'self'`, and only that
  response widens `form-action` to `https://github.com`
  (`SecurityHeaders.csp/1`).
- `installed` takes no state. GitHub's own list of this app's installations
  (fetched with the app's JWT) decides what can be stored, so a forged
  `installation_id` can only pick another installation of the same app. The
  same lookup backs *Check installation* in Settings, for an org owner who
  installs the app without being signed in to OpsCenter.
- A new registration forgets the installation of an earlier app.
- `remove/0` forgets the app credentials only; the OAuth token stays.
- The app name defaults to `OpsCenter <host>` and is cut to GitHub's 34
  characters; it must be unique on GitHub, so Settings lets the admin choose.
- The secrets store trims a trailing newline from the private key; the key
  still decodes.
