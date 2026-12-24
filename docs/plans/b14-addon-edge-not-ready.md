# B-14: add-on mounts say "edge not ready" once, and name a real project

With `:addon_edge_mounts` on, OpsCenter syncs `paths.map` to every
file-model edge each HAProxyDeriver tick (30 s). An edge only has that map
after the haproxy role ran with `haproxy_addon_mounts: true`. Until then the
host agent's write fails with `{:error, :eacces}` (root-owned
`/etc/haproxy`, no map file) and OpsCenter logs a warning per host per
tick: about 140 in 15 minutes on two hosts, enough to raise a log alert.
Nothing is mis-routed; the noise hides the real state.

A second gap: `edge_project` is only checked for slug *format*. A typo
(dashes for underscores) mounted the add-on on a backend that doesn't
exist, every request got a 503, and `mount_status/1` said "mounted".

## Change

1. **HAProxyConfigSync remembers an edge that isn't ready.** A map write
   that fails with a file-system error (`:eacces`, `:enoent`, `:erofs`,
   `:enotdir`) marks `{server, file}` not ready. It logs one warning that
   says what to run, then retries that pair every 5 minutes (not every
   30 s), quietly. The first success logs once and clears it. RPC and
   other errors keep warning as before.
2. **`Addons.mount_status/1`** returns `{:not_mounted, :edge_not_ready}`
   when the add-on would be mounted but an edge has no writable
   `paths.map`. `edge_entries/0` keeps ignoring edge readiness, so the
   desired map is ready to write the moment the edge is.
3. **`edge_project` must name an existing project.** `Addons.create/2`
   refuses an unknown slug with a message naming it. The status cache
   records whether the project exists, so an add-on whose project was
   renamed or deleted later shows `{:not_mounted, :unknown_project}` and
   gets no `paths.map` entry (no 503 route).
4. **Settings → Add-ons** shows both reasons in words, and the form's edge
   project is a select of existing project slugs instead of free text.

## Tests first

- Pure sync bookkeeping: first file-system failure warns once and marks
  not ready; repeats are quiet and wait 5 min; success clears it and logs
  once; an RPC error still warns.
- `mount_status/1`: `:edge_not_ready` while an edge is marked; `:mounted`
  after it clears; `edge_entries/0` unchanged by readiness.
- `create/2` refuses an unknown `edge_project`; a known one works.
- A cached status with an unknown project gives `:unknown_project` and no
  edge entry.

## Decisions during the build

- Readiness lives in `:persistent_term`, written only on a change of state
  (first failure, each 5-minute retry, recovery), never per tick.
- `edge_entries/0` deliberately ignores readiness; otherwise the desired map
  would be empty when the edge becomes ready and the mount could never come
  back (`mount_status/1` and the sidebar do consider it).
- The project check runs at refresh (cached in the status) and at create,
  not per render. A cache without the flag counts as known.
- If the project table can't be read, `project_exists?/1` answers true: a
  read failure must not unmount a working add-on.
- The edit form has no update path for `edge_project` today (create only),
  so only create validates.
