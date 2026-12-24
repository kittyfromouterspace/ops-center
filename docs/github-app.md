# GitHub access: the GitHub App

OpsCenter talks to GitHub to read branch heads (lost-webhook detection),
discover release tags, add deploy keys, set up webhooks and branch protection,
and write issues. It can do that in two ways:

| | GitHub App (recommended) | OAuth user token |
|---|---|---|
| Belongs to | the app's installation on your organisation | the person who connected |
| Reaches | only the repositories the app is installed on, with the permissions below | every repository that person can reach (`repo` scope) |
| Lifetime | one-hour tokens, minted on demand from the app's private key | never expires (classic OAuth App), or 8 hours (GitHub App user token with expiry on) |
| Survives the person leaving | yes | no |
| Push events | one webhook for every installed repository | one webhook per repository |

`OpsCenter.Infrastructure.GitHubToken` decides: when the app's id, private key
and installation id are stored it uses installation tokens, otherwise the OAuth
token. Settings → GitHub shows which one is in use and whether GitHub still
accepts it.

## Set it up

Each OpsCenter installation registers its own app. Never share one app (and so
one private key) between installations.

1. **Create the app.** Settings → GitHub → *GitHub App*. Enter your
   organisation's login (leave it empty for a personal account) and a name
   that is unique on GitHub (34 characters at most), then *Create GitHub App*.
   OpsCenter shows what the app will be allowed to do; *Continue to GitHub*
   opens GitHub's new-app page with everything filled in. Confirm there. You
   need to be an owner of the organisation (or have the app manager role).
2. **GitHub hands the credentials to OpsCenter.** GitHub redirects back with a
   one-time code; OpsCenter exchanges it for the app's id, client id and
   secret, webhook secret and private key and stores them in its secret store.
   Nobody copies a secret.
3. **Install the app.** OpsCenter sends you on to the app's install page. Pick
   *All repositories* or the repositories OpsCenter deploys. GitHub sends you
   back and OpsCenter records the installation. If an organisation owner who
   is not signed in to OpsCenter installs it, press *Check installation* in
   Settings afterwards.
4. **Check.** Settings shows *Connected via GitHub App* and *Installed on
   <your org>*. The next head poll and release check run with an installation
   token.
5. **Retire the personal token.** Once the app works, *Disconnect GitHub* in
   Settings removes the stored OAuth token, and the person who connected can
   revoke OpsCenter under GitHub → Settings → Applications.

Per-repository webhooks made before the app keep working. New projects get no
per-repository webhook (the app's webhook delivers their pushes); deploy keys
are still created per project. `setup_github` with `webhook: true` still makes
a per-repository hook when you want one.

## What the app may do

| Permission | Used for |
|---|---|
| Contents: read | branch heads, release tags |
| Metadata: read | required by GitHub |
| Administration: write | deploy keys, branch protection |
| Repository hooks: write | per-repository webhooks (only when asked for) |
| Issues: write | ticketing |

With the Agents add-on enabled, the app also asks for these, for the add-on's
narrow tokens (`POST /api/internal/github-token`, one repository at a time):

| Permission | Used for |
|---|---|
| Contents: write | pushing the add-on's branches |
| Pull requests: write | opening and updating its pull requests |
| Commit statuses: write | posting `ops-center/quality-gate` |
| Checks: read | reading check runs as merge evidence |

An app registered before the add-on was enabled doesn't ask for them. GitHub
has no API to change an app's permissions, so Settings → GITHUB →
"Permissions" says what's missing and links to the step that fixes it:

1. The app's owner adds the permissions on the app's permissions page on
   GitHub ("Add them on GitHub").
2. The installation's owner accepts them on the installation page ("Review
   and accept on GitHub"). GitHub also emails them.

Until both are done, the token endpoint answers a write request with 409
`permission_not_granted` and names the permission.

The add-on's project gets its grant (`OPS_CENTER_GITHUB_TOKEN_GRANT`) only
with `GITHUB_MINT=enabled` in its config, set on the project page or with
`set_config_key`. `GITHUB_TOKEN_MINT=enabled`, the name in v1.1.38, still
works.

Event: `push`. The app is private: only its owner can install it.

## Rotate the private key

1. On GitHub, open the app's settings and *Generate a private key*. GitHub
   keeps both keys valid.
2. On OpsCenter's Secrets screen, replace the value of service `github`, key
   `app_private_key` with the whole new PEM file. OpsCenter notices the change
   and mints with the new key from the next request.
3. Delete the old key on GitHub.

## When GitHub refuses access

The `github_token_rejected` alert says which part of OpsCenter saw the refusal
(`source`) and in which mode (`mode`); see the runbook
`infrastructure/runbooks/github-token-rejected.md`. In app mode the common
causes are a deleted private key, a removed installation (OpsCenter forgets an
installation GitHub reports as deleted or suspended) or a wrong app id.

## Remove the app

*Remove GitHub App credentials* in Settings forgets the app's credentials;
OpsCenter falls back to the OAuth token if one is stored. Delete the app on
GitHub (app settings → *Advanced* → *Delete GitHub App*) afterwards.
