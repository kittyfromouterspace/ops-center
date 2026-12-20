# Add-ons

An add-on is a separate service that extends ops center. Ops center's edge
serves it under a path (the Agents add-on at `/agents`), and it appears in
ops center's sidebar. It runs as its own application, with its own
releases, and can be closed source.

Core keeps a registry of add-ons (`OpsCenter.Addons`, B-5059). Register one
under **Sys Config → Add-ons**:

- **slug**: lowercase, unique; it must match the manifest's `slug`;
- **name**;
- **base URL**: where core reaches the add-on's API;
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
| `mount_path` | The path ops center's edge serves the add-on's pages under. It starts with `/` and has no `..`. |
| `capabilities` | `ui`: has pages, so gets a sidebar section. `approvals`: contributes cards to `/approvals`. `pulse`: serves an activity pulse. Unknown values are ignored. |
| `nav` | Sidebar entries. `path` is relative to `mount_path`. `min_role` is `admin`, `user` or `mission_user` (default `admin`). `icon` is optional and must be one of: `hero-home`, `hero-play`, `hero-folder`, `hero-user-group`, `hero-chart-bar`, `hero-cpu-chip`, `hero-sparkles`, `hero-bolt`, `hero-cog-6-tooth`, `hero-puzzle-piece`. |

An add-on is shown in the sidebar only when it is enabled, its last check
succeeded, and it has the `ui` capability. Entries are filtered by the
signed-in user's role. Pages read the cached result and never call an
add-on while rendering. Sidebar links are full page loads, because the
pages belong to the add-on.

The `agents` entry, from the registry or the environment, is also where
the approvals screen and the phone API reach the coding-agent service.
