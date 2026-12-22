# Add-on path mounts on the file-model edge; no dead add-on links

## Problem

Add-on path mounts (B-5061: `https://<core>/agents` routed to the add-on's
backend) exist only with the static edge (`haproxy_static_edge`). An
installation on the file-model edge registers a healthy add-on, and the sidebar
lists its links, but every link reaches core: Not Found.

## Change

- **HAProxy role.** `haproxy_addon_mounts` (default false) renders the mount
  block and deploys `paths.map` without the static edge. The static edge keeps
  them as before. On the file-model edge, fusebox appends its per-domain
  `use_backend` rules after the base config, so the mount rule (in the base)
  is evaluated first, as on the static edge.
- **Map sync.** `HAProxyConfigSync.sync_domain_maps/0` syncs `paths.map` when
  `:addon_edge_mounts` is on, with or without the static edge. The domain maps
  stay static-edge only.
- **Nav.** `Addons.nav_for/1` lists an add-on's links only while its mount is
  live, i.e. it is among `edge_entries/0`. A healthy add-on whose mount isn't
  live gets no dead links.
- **Settings.** The add-ons table shows the mount: "mounted at /x", or why not
  (mounts off, no edge project, path used by core, invalid path, not healthy).

The companion host change makes fusebox write the map file as well as the
runtime map, so a reload (every deploy on the file-model edge) keeps mounts.

## Tests

- Role: the template renders the mount block with `haproxy_addon_mounts` alone
  and not with neither toggle; `haproxy -c` passes on a rendered config.
- Core: `desired_maps/0` per toggle combination; `nav_for/1` with and without a
  live mount; `mount_status/1` reasons.
