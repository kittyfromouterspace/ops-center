# B-5063: shared nav (core side)

Owner decision 2026-12-21: browser fetch. Agents pages under `/agents` fetch
ops center's sidebar from the user's own browser, same origin, with the
session cookie; the forge stores no user tokens.

## Core
- `OpsCenterWeb.Nav`: `load/2` (missions with status, approvals count,
  healthy add-ons) and `sections/2` (role-filtered sections as data).
- The layout renders its sidebar from `Nav.sections/2`.
- `GET /nav` on the browser pipeline (session, TOTP): the same sections as
  JSON, `Cache-Control: no-store`, no CORS, 401 when signed out.

## Forge (ops-center-agent, separate change)
- In mount mode, a hook fetches `/nav` and renders it with DOM text nodes,
  same-origin relative links only; the forge's own nav stays as the
  fallback.

## Tests first
- sections per role (admin, user, mission user), approvals badge, add-on
  section;
- `/nav`: 401 signed out, admin JSON + no-store, mission user without admin
  entries and with only their own missions;
- parity: every JSON link is in core's rendered sidebar.
