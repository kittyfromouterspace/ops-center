# B-5194: every HAProxy reload saves the server state first (core side)

HAProxy keeps its servers' check state across a reload only if `show servers
state` is written to `haproxy_server_state_file` right before the reload. Only
Fusebox's `assemble_and_reload` does that today. These reload HAProxy without
it:
- the role's `Reload haproxy` handler;
- the certbot deploy hook;
- an operator's `systemctl reload haproxy`.

After such a reload every server starts DOWN until its checks pass (about 20 s
on an install after a role run).

## Fix: in the unit, not in each caller

The role's systemd drop-in (`haproxy.service.j2`, deployed as
`haproxy.service.d/override.conf`) redefines `ExecReload`:

    ExecReload=
    ExecReload=-/usr/local/sbin/haproxy-save-server-state
    ExecReload=/usr/sbin/haproxy -Ws -f $CONFIG -c -q $EXTRAOPTS
    ExecReload=/bin/kill -USR2 $MAINPID

- The empty `ExecReload=` resets the vendor list. A drop-in line on its own
  would be appended after the `kill`, which is too late.
- The last two lines are the vendor unit's own (Debian and Ubuntu), so the
  config check still guards the reload.
- The leading `-` means a failed save never blocks a reload.

`haproxy-save-server-state` is a small script the role installs. It calls
`fusebox-ctl eval` on `Fusebox.HAProxy.save_server_state()` (host B-5194),
under a timeout, and always exits 0. It logs to stderr, which ends up in the
haproxy unit's journal, when Fusebox is missing, times out or reports an
error. The save itself stays in Fusebox because under the static edge it has
to merge with the cutover seed (B-613). A second implementation in the role
would drift.

Without Fusebox (a fresh host before its first deploy) the reload starts with
fresh checks, as it does today.

## Tests first

- Render: the drop-in resets `ExecReload=` and lists save, check and USR2 in
  that order; the save line carries `-`.
- Script, with a stand-in `fusebox-ctl` (path overridable by env for the
  test): `:ok` exits 0 quietly; an error, a missing ctl and a hang past the
  timeout all exit 0 with a message on stderr.
- The role installs the script and deploys the drop-in before the HAProxy
  handlers run (the drop-in notifies `Reload systemd`, which is defined first).

## Rollout

Ships with the host change in the same release. Running the role deploys the
drop-in and the script (`--tags haproxy`, skipping the other plays tagged
haproxy). Until the host is upgraded the call fails, which is harmless.
