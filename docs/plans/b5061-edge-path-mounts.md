# B-5061: add-on path mounts at the edge

Epic B-5056 ("Agents"). Core's edge serves an add-on's UI under a path of core's own host (`https://<core>/agents/...`), routed to the add-on's backend, so the user has one origin and one sidebar.

## Design

**Template (`haproxy-base.cfg.j2`, static edge only)**
- A third runtime map, `paths.map`. Keys are `<core host><mount>/` and values are `be_<project>`.
- The lookup `base,lower,regsub($,/),map_beg(paths.map)` runs before the host maps. Appending `/` makes the match segment-exact: `/agents`, `/agents/` and `/agents/x` hit, `/agentsx` does not.
- On a hit:
  - `<mount>/api`, `<mount>/mcp` and `<mount>/dashboard` are denied with 404, because machine APIs stay on the add-on's own host;
  - core's session cookie is removed from `Cookie`;
  - client-sent `X-Forwarded-*` and identity headers are removed, and Proto/Port are set again;
  - `use_backend` sends the request to the mount's backend. WebSocket upgrades take the same path.
- With an empty map nothing changes.

**Core**
- `Addon` gains `edge_project`, the project whose `be_<slug>` serves the mount. The environment entry reads `CODING_AGENT_EDGE_PROJECT`.
- `Addons.edge_entries/0` returns `{key, backend}` pairs for each add-on that:
  - is enabled;
  - is healthy, with its mount path taken from the manifest;
  - names an `edge_project`;
  - has a single-segment mount that does not shadow a core route.
- `ADDON_EDGE_MOUNTS` is off by default. Until the security review (B-5064) passes, no entries are produced.
- `HAProxyConfigSync.sync_domain_maps/0` also reconciles `paths.map` on every edge, through Fusebox's existing generic `sync_domain_map/2`. Add-on changes trigger a sync, so disabling an add-on removes its entry.

## Tests
- Unit: entry derivation (disabled, unhealthy, no project, multi-segment or shadowing mount, switch off) and the sync covering the third map.
- `haproxy -c` on the rendered template, in a container, tagged.
- A tagged integration test with a real HAProxy and two stub backends:
  - the mount wins over the host route, and `/agentsx` does not;
  - a WebSocket upgrade follows the mount;
  - API paths are denied;
  - core's cookie and spoofed identity headers never reach the add-on.
