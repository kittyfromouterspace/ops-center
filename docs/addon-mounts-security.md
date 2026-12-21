# Add-on mounts: security review (B-5064)

Reviewed 2026-12-21, before `ADDON_EDGE_MOUNTS` is turned on. Scope: an add-on served by ops center's edge under a path of ops center's own origin (Agents at `/agents`).

## The trust boundary

A path mount shares ops center's origin. To the browser, an Agents page and an ops center page are the same site, with the same origin. **Code that runs on a mounted page can act as the signed-in user in ops center.** Every control below either makes such code harder to get onto the page, or limits what it can reach without a visible step. None of them turns a mount into a separate security boundary; only a separate origin would.

Therefore:
- Mount only add-ons you would trust as part of ops center itself: first-party, built from reviewed source, released by you.
- Mounting is off by default (`ADDON_EDGE_MOUNTS=false`), and only admins can open Agents.

## Findings

### Controls in place

| Area | Control | Where |
|---|---|---|
| Core's session cookie | Removed from every request to a mount, so the add-on never receives it. HttpOnly, so page scripts cannot read it. | edge (B-5061), endpoint |
| Overwriting core's session | A mount response that sets core's session cookie is refused (502). | edge (B-5064, #34) |
| Spoofed identity | Client-sent `X-Forwarded-*` and identity headers are removed on a mount. | edge (B-5061) |
| Machine APIs | `<mount>/api`, `/mcp`, `/dashboard` answer 404 at the edge. | edge (B-5061) |
| Script injection on Agents pages | `script-src 'self'`, no inline script or eval, `object-src 'none'`, `base-uri 'self'`. | add-on CSP (B-5062) |
| Calls from Agents pages | `connect-src` allows only `<origin>/agents/`, `<origin>/nav` and the mount's websocket, so fetch, XHR and WebSocket cannot reach core's endpoints, its API or its LiveSocket. | add-on CSP (B-5064) |
| Frames and workers | `frame-src 'none'`, `worker-src 'none'`: no same-origin frame of a core page to script. Core sends `frame-ancestors 'none'`, and Agents now does too. | both CSPs |
| CSRF on core forms | Phoenix `protect_from_forgery` on the browser pipeline; the token is bound to core's session and is never sent to the add-on. LiveView checks the same token. | core router |
| Core's API | Bearer tokens only (`ApiAuth`, `/api/socket`): there is no cookie for a page script to ride on. | core |
| Cross-site requests | Session cookie is `SameSite=Lax`; the LiveSocket's `check_origin` is the core host. | core endpoint |
| `GET /nav` | Read-only, `no-store`, no CORS headers, so other origins cannot read it. | core (B-5063) |
| Sign-in consent skip | Only for clients registered with `skip_consent`, and only for requests the OAuth server has validated (registered redirect URI, scope, PKCE). A code can only go to the add-on's own registered callback. | core (B-5092) |

### Residual risks

1. **Script on a mounted page opens a core page in a new window and drives it.** CSP has no control over navigation, and a window opened on the same origin is fully scriptable by its opener. Through it, a script can read core pages (CSRF tokens included) and click through core's UI as the user. `connect-src` does not apply to that window. **So any XSS in an add-on works like an XSS in ops center for the signed-in user.** The Agents CSP makes XSS unlikely but cannot rule it out. *Mitigation: B-5106, step-up TOTP: the most sensitive actions need a code confirmed in the last 10 minutes.*
2. **A malicious or compromised add-on build controls its own response headers**, so it can drop its own CSP and run anything with the user's ops center rights. Only who can publish the add-on's build limits this. The add-on's CSP is also its own to keep: one that forgets it gets no protection. *Mitigation: B-5105 (the edge sets the mount CSP, so an add-on cannot relax it). This does not stop a malicious add-on, whose own scripts are `'self'`; that case stays covered by the trust rule above.*
3. **Core has no step-up authentication.** TOTP is checked once per session, so code acting as the user can also reveal and edit secrets, change roles, approve users, revoke fleet keys and change the add-on registry with no further prompt. *Mitigation: B-5106, step-up TOTP. Users without TOTP cannot run these actions at all.*

### Not a risk here

- Requests from other sites: there is no cookie on a mount, the CSRF token is session-bound, and responses carry no CORS headers.
- The add-on reading core's cookie: it is stripped at the edge, and HttpOnly in the browser.

## The alternative: a separate origin

Serving an add-on on its own host (e.g. `agents.<core host>`) removes risks 1 and 2: the browser then isolates the add-on from ops center. The cost is a second certificate and host route, and the shared sidebar would need CORS with credentials (or a `postMessage` bridge) instead of a same-origin fetch. The path mount was chosen for one sign-in and one origin (epic B-5056); this note keeps the trade-off on record.
