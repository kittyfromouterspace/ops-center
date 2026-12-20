# B-5059: an add-on registry in core

Epic B-5056 ("Agents"). Core gets a general way to know about installed
add-ons. An add-on is a separate service served under a path on core's
edge, and it describes itself with a manifest. Its pages show up in core's
sidebar. The Agents add-on (`/agents`) is the first.

## Model

**`OpsCenter.Domain.Addon`** (table `addons`), admin-only:

- `slug`: unique, lowercase, `[a-z][a-z0-9_-]*`.
- `name`.
- `base_url`: where core reaches the add-on's API. The manifest is at
  `<base_url>/api/addon/manifest`.
- `credential_key`: the name of an encrypted `Secret` in service `addons`,
  holding the bearer core presents. The registry never holds the value.
- `enabled`.

**The manifest** (contract version 1, the Agents add-on serves it already):

```json
{"slug": "agents", "name": "Agents", "version": "1.0.0", "contract_version": 1,
 "mount_path": "/agents", "capabilities": ["ui", "approvals", "pulse"],
 "nav": [{"label": "Overview", "path": "/", "min_role": "admin"}]}
```

A manifest is rejected when:
- the contract version is not supported;
- the slug differs from the registry entry;
- the mount path does not start with `/`;
- a nav entry has no label or path, or has an unknown role.

## Behaviour

- **`OpsCenter.Addons`**:
  - `list/0` returns the enabled entries. When `CODING_AGENT_URL` is set and
    no entry is named `agents`, the environment counts as an implicit
    `agents` entry, with `CODING_AGENT_TOKEN` as its credential. Existing
    installs keep working unchanged.
  - `refresh/0` fetches every manifest and caches the result per slug:
    healthy with the manifest, or unhealthy with the reason.
  - `nav_for/1` returns the sidebar sections for a user: healthy add-ons
    with the `ui` capability, entries filtered by the user's role
    (admin > user > mission_user).
- **`OpsCenter.Addons.Monitor`**: refreshes every 60 s. It is off in tests
  (`:start_addon_monitor`). Pages read only the cache and never call an
  add-on while rendering.
- **`CodingAgent`** takes its URL and token from the `agents` entry (the
  registry entry, else the environment). It doesn't wait for the manifest,
  so approvals work during a manifest outage.
- **Sidebar**: one section per healthy add-on with a UI, titled by the
  manifest name ("Agents"). Its links are `mount_path <> path`, as full
  page loads, because the pages belong to another application.
- **Settings → Add-ons tab**:
  - a list with health, version and last check;
  - add an entry (slug, name, base URL, token; the token is written to the
    secret store);
  - enable/disable, delete, check now.

## Tests first

- **Manifest parsing:** valid; wrong contract version; slug mismatch; bad
  mount path; bad nav entry.
- **Environment fallback:** used without an entry, ignored once an `agents`
  entry exists.
- **Refresh:** a healthy add-on appears in the sidebar nav. An unreachable
  one, a rejected manifest, or a disabled entry is hidden.
- **Roles:** a `user` sees only entries whose `min_role` is `user` or lower.
- **CodingAgent:** uses the registry entry's URL and decrypted token.
- **Settings tab:** add, disable, delete and check now, admin-only. The
  token never appears in the page.
- **Sidebar:** renders the Agents section with prefixed links.

## Out of scope

The edge path map (B-5061) and the shared nav for add-on pages (B-5063).
