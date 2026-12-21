# B-5092: skip the OAuth consent screen for first-party clients

Epic B-5056 (Agents). In mount mode the add-on sends `/login` straight to
ops center's OAuth authorize endpoint (B-5062). The consent screen it meets
on first use is friction with no meaning for a first-party add-on served
under ops center's own origin.

## Change

1. `OauthClient.skip_consent` (boolean, default false). Set only by static
   registration, never by a request:
   - an `OPSCENTER_OAUTH_STATIC_CLIENTS` entry with `"skip_consent": true`;
     reconcile keeps the flag in step with config (no key = off);
   - `mix ops_center.oauth.register_client <name> --skip-consent`.
2. `OpsCenterWeb.Plugs.FirstPartyConsent`, piped in front of the consent
   routes. On `GET /oauth/authorize` with a signed-in user, a request the
   library itself validates (client, redirect URI, scope, PKCE) and a client
   with `skip_consent`, it records consent via `Authorize.grant_consent!`.
   The library then finds prior consent and issues the code. Anything else
   passes through untouched (consent page, errors, sign-in redirect).
3. docs/addons.md: register the add-on's client with `skip_consent`.

## Tests first

- skip_consent client: code redirect, no consent page, consent row stored;
- normal client: consent page as before;
- invalid redirect URI or scope on a skip_consent client: nothing granted;
- no session: sign-in redirect, nothing granted;
- reconcile sets and clears the flag; mix task flag sets it.
