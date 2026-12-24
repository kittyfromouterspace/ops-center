# Add-ons

An add-on is a separate service that extends ops center. Ops center's edge
serves it under a path (the Agents add-on at `/agents`), and it appears in
ops center's sidebar. It runs as its own application, with its own
releases, and can be closed source.

Core keeps a registry of add-ons (`OpsCenter.Addons`, B-5059). Register one
under **Sys Config → Add-ons**:

- **slug**: lowercase, unique; it must match the manifest's `slug`;
- **name**;
- **base URL**: where core reaches the add-on's API. For an add-on that runs
  as a project of this installation, use its internal name,
  `http://<slug with - for _>.internal:<port>` (e.g.
  `http://ops-center-agent.internal:4000`): the host agent keeps that name
  pointed at the project's running VMs, so it survives deploys. It needs the
  `unbound` role on the Firecracker hosts (see `docs/infrastructure.md`);
- **token**: the bearer core presents to the add-on. It is stored encrypted
  in the secret store (service `addons`, key `<SLUG>_TOKEN`) and never shown
  again.

If an install sets `CODING_AGENT_URL` and `CODING_AGENT_TOKEN` and has no
registry entry named `agents`, those settings act as an implicit `agents`
entry. They show read-only on the Add-ons tab.

## Manifest contract (version 1)

Core fetches `GET <base URL>/api/addon/manifest` with
`Authorization: Bearer <token>` every minute, and when an admin clicks
"Check now".

```json
{
  "slug": "agents",
  "name": "Agents",
  "version": "1.0.0",
  "contract_version": 1,
  "mount_path": "/agents",
  "capabilities": ["ui", "approvals", "pulse"],
  "nav": [
    {"label": "Overview", "path": "/", "min_role": "admin", "icon": "hero-cpu-chip"},
    {"label": "Executions", "path": "/runs", "min_role": "admin"}
  ]
}
```

| Field | Meaning |
| --- | --- |
| `contract_version` | Must be one core supports (currently `1`). Otherwise the add-on is marked unhealthy. |
| `slug` | Must equal the registry entry's slug. |
| `mount_path` | The path ops center's edge serves the add-on's pages under. It starts with `/` and has no `..`. Only a single segment that no ops center route uses can be mounted at the edge (see below). |
| `capabilities` | `ui`: has pages, so gets a sidebar section. `approvals`: contributes cards to `/approvals`. `pulse`: serves an activity pulse. Unknown values are ignored. |
| `nav` | Sidebar entries. `path` is relative to `mount_path`. `min_role` is `admin`, `user` or `mission_user` (default `admin`). `icon` is optional and must be one of: `hero-home`, `hero-play`, `hero-folder`, `hero-user-group`, `hero-chart-bar`, `hero-cpu-chip`, `hero-sparkles`, `hero-bolt`, `hero-cog-6-tooth`, `hero-puzzle-piece`. |

An add-on is shown in the sidebar only when it is enabled, its last check
succeeded, and it has the `ui` capability. Entries are filtered by the
signed-in user's role. Pages read the cached result and never call an
add-on while rendering. Sidebar links are full page loads, because the
pages belong to the add-on.

The `agents` entry, from the registry or the environment, is also where
the approvals screen and the phone API reach the coding-agent service.

## Path mounts at the edge

An add-on's pages can be served under a path of ops center's own host, for
example `https://ops.example.com/agents`. The user then has one origin and
one sidebar. The edge routes the mount to the add-on's backend; everything
else on the host still goes to ops center.

A mount is published only when all of these hold:

- `ADDON_EDGE_MOUNTS=true`. It is off by default; turn it on only after the
  mount security review (B-5064).
- The add-on is enabled and its last check succeeded.
- The entry names its **edge project**: the project whose edge backend
  (`be_<slug>`) serves the add-on. Set it in Settings → Add-ons, or with
  `CODING_AGENT_EDGE_PROJECT` for the environment entry.
- The manifest's `mount_path` is one path segment (`/agents`) that no ops
  center route uses.

The mount is served on every host in `ADDON_MOUNT_HOSTS` (comma-separated).
By default that is the endpoint's own host.

Ops center keeps `/etc/haproxy/paths.map` current on every edge over the
stats socket, with no reload. Disabling or deleting an add-on removes its
entry. This needs either the static edge (`haproxy_static_edge`) or, on the
file-model edge, `haproxy_addon_mounts: true` in the HAProxy role (B-13),
plus `ADDON_EDGE_MOUNTS=true` on ops center.

An add-on proposes its mount and links in its manifest (`mount_path`, `nav`);
the admin decides whether it is mounted by picking the project that serves it
(`edge_project`, a project that exists here) on the add-ons screen. Ops center
mounts it only while it is
healthy and its `mount_path` is one segment that none of ops center's own
pages use. The add-ons screen shows "mounted at /x" or the reason it is not,
including an edge that can't take `paths.map` yet (B-14): ops center then
logs that once per edge, retries every 5 minutes, and the screen says to run
the HAProxy play with `haproxy_addon_mounts: true`.
With mounts on, the sidebar shows an add-on's links only while its mount is
live, so a dead mount never offers links that land on ops center's Not Found.

On a mount, the edge:

- matches whole path segments only: `/agents` and `/agents/x` are mounted,
  `/agentsx` is not;
- answers 404 for `<mount>/api`, `<mount>/mcp` and `<mount>/dashboard`,
  because machine APIs stay on the add-on's own host
  (`haproxy_mount_denied_paths`);
- removes ops center's session cookie (`haproxy_core_session_cookie`), so
  the add-on never receives it;
- refuses (502) any add-on response that sets ops center's session cookie.
  The mount shares ops center's origin, so such a cookie would replace the
  user's ops center session. An add-on sets only its own cookies, scoped to
  its mount path;
- removes client-sent `X-Forwarded-*` and identity headers, then sets its
  own;
- sends WebSocket upgrades to the same backend.

What a mount does and does not protect, and the trust an add-on needs before
it is mounted: [addon-mounts-security.md](addon-mounts-security.md).

The rules are tested against a real HAProxy:
`mix test --only external_containers test/ops_center/infrastructure/haproxy_mount_edge_test.exs`
(needs podman and python3).

## Sign-in for a mounted add-on

A mounted add-on signs its users in with ops center's OAuth server (the
Agents add-on does this in mount mode: no password of its own). Register
its OAuth client as **first-party**, so users go straight through with no
consent screen (B-5092). Either add it to `OPSCENTER_OAUTH_STATIC_CLIENTS`:

```json
[{"client_name": "agents",
  "redirect_uris": ["https://ops.example.com/agents/auth/ops_center/callback"],
  "scope": "api",
  "skip_consent": true}]
```

or run `mix ops_center.oauth.register_client agents --redirect-uri <uri>
--skip-consent` where mix is available. The printed `client_id` goes into
the add-on's own config.

Only static registration can set the flag, and only a literal `true` does.
Config is the source of truth: removing the key turns the skip off at the
next boot. Ops center still validates the request in full (client,
redirect URI, PKCE, scope) and the user must be signed in, with the second
factor done, before consent is recorded. Mark only clients that run on
your own infrastructure and are served under ops center's origin.

## Bringing up a mounted add-on, step by step

For an add-on that runs as a project of this installation, as the Agents
add-on does. Do the steps in order; each one has a check.

1. **Deploy the add-on as a project.** Its `SECRET_KEY_BASE` must be at least
   64 bytes. Phoenix's cookie session store refuses a shorter one, and every
   request that writes the session (a login) then fails with
   `cookie store expects conn.secret_key_base to be at least 64 bytes`.
   Projects provisioned before B-15 got 43 characters. Provisioning now logs
   a warning for a short key, and never replaces it by itself. Set a new value
   (for example `openssl rand -base64 64 | tr -d '\n'`) on the secrets screen.
   For an `env_file` binding the reconciler applies it and restarts the
   project in place. *Check:* `get_env <project>` shows a new timestamp on
   `SECRET_KEY_BASE`, and the project's logs show it started again.
2. **Register its OAuth client** as first-party (see "Sign-in for a mounted
   add-on" below). The redirect URI is
   `https://<ops center host><mount_path>/auth/ops_center/callback`.
3. **Register the add-on** under Settings → Add-ons: base URL
   `http://<slug with - for _>.internal:<port>`, a token, and the **edge
   project**. The edge project is the project's **slug**, exactly as
   `list_projects` shows it (`ops_center_agent`, not `ops-center-agent`).
   The form only checks its format (B-14). A wrong name mounts the path at a
   backend that does not exist, and the edge answers 503.
4. **Give the add-on the same token.** Core sends the token as a bearer; the
   add-on must hold the same value (the Agents add-on reads
   `AGENT_CORE_TOKEN`, bound to `addons/AGENTS_TOKEN`). A `bundle` binding
   reaches the VM only when it starts, so restart the add-on after every
   token change. Until both sides agree, every check gets 401: the add-on is
   marked unhealthy, its mount is withdrawn, and its links disappear.
   *Check:* no `add-on <slug>: the manifest request returned HTTP 401`
   warning in ops center's log; Settings → Add-ons shows it healthy.
5. **Turn mounts on:** `ADDON_EDGE_MOUNTS=true` in ops center's config, and on
   the file-model edge `haproxy_addon_mounts: true` in the HAProxy role's
   inventory, then run the role.
   - The role writes `haproxy-base.cfg`. HAProxy runs `haproxy.cfg`, which
     fusebox assembles from it. From v1.1.31 the role's reload goes through
     `haproxy-reassemble` (fusebox assembles, then reloads). On v1.1.30 and
     earlier a plain reload reloaded the old assembled file: the mount stayed
     missing until fusebox reassembled. Running
     `Fusebox.HAProxy.assemble_and_reload()` on each edge did that.
   - *Check:* ops center logs no `paths.map` warnings. An `eacces` warning
     means the map file does not exist yet (the role has not run). `Unknown
     map identifier` means the running HAProxy has no mount block (it has not
     reassembled).
6. **Verify from outside:**
   - `GET <mount>` answers 302 to the add-on's login, and the login to
     `<mount>/auth/ops_center`, then to ops center's `/oauth/authorize`;
   - `GET <mount>/api` answers 404 (machine paths stay off the edge);
   - Settings → Add-ons says "mounted at <mount>".

### When it does not work

| What you see | Cause | Fix |
| --- | --- | --- |
| No add-on section in the sidebar | Add-on unhealthy, disabled, without the `ui` capability, or (with mounts on) not mounted | Settings → Add-ons shows the state and the mount status |
| Links render ops center's Not Found (404) | The mount is not live at the edge | Steps 3 and 5. Check `paths.map` warnings in ops center's log |
| `<mount>` answers 503 | The map points at a backend that does not exist | The edge project is not the project's slug (step 3). Since B-14 ops center refuses an unknown project and shows "its edge project is not a project here" for one that disappeared |
| "an edge has no paths.map yet" on the add-ons screen | The HAProxy role hasn't run with `haproxy_addon_mounts: true` on that edge | Run the HAProxy play for that host; the mount goes live within 5 minutes |
| 401 warnings for the manifest, mount gone | Core and add-on tokens differ | Step 4; restart the add-on after a token change |
| A page answers 500, the add-on logs `secret_key_base to be at least 64 bytes` | Short `SECRET_KEY_BASE` | Step 1 |
| After a VM recycle, the add-on is down for minutes; ops center logs `SecretsBundle: unknown token` | The new VM presented a stale boot token; the boot-token refresher heals it in a few minutes (B-16) | Wait for the refresh, or restart in place (a config change) instead of a recycle |

## Dev secrets for the coding agent (B-19)

The Agents add-on runs code it wrote and code from pull requests. It never
gets a project's production secrets. Instead, a project can have a separate
**dev set**: secrets under the service `dev/<slug>`. The agent fetches that
set when a job on the project starts, keeps it in memory for that job only,
and passes it to the job's tools and tests.

**Add a project's dev secrets.** On the Secrets screen, add each one with
service `dev/<project slug>` and the env var name as the key, for example
`dev/shop` / `STRIPE_SECRET` with a Stripe *test* key. Use values that only
work against test systems. Keys that are not env var names (`A-Z`, digits,
`_`, starting with a letter) are skipped. Turn a key off to stop handing it
out.

**Let the agent fetch them.** Set `DEV_SECRETS=enabled` in the Agents
add-on project's config (`set_config_key`). Ops Center then issues it a
`:dev_secrets_reader` grant as `OPS_CENTER_DEV_SECRETS_GRANT`, the only
credential `POST /api/internal/dev-secrets/:slug` accepts. The shared
internal token is refused.

What the endpoint does and doesn't do:

- It returns only the active keys of `dev/<slug>`. It never returns the
  project's bindings, another service, or another project's set.
- Platform projects have no dev set (403); an unknown project is 404.
- At most 30 fetches a minute per grant (429 with `Retry-After`).
- Every fetch writes an operator action `dev_secrets_fetched` on the project,
  naming who fetched and which keys. Values never reach the audit or logs.

To stop all fetching, remove `DEV_SECRETS` from the add-on's config; the
grant stops being rendered at the next config apply.
