# B-5194: Ansible and certbot reload HAProxy through Fusebox (core side)

## What happened

After a role run on an install, the control plane backend's servers were DOWN
(L4CON) for about 20 s, and the new add-on mount block never went live.

The first diagnosis (no server-state save before a non-Fusebox reload) was
wrong. The real cause is the file HAProxy loads:

- The role templates `/etc/haproxy/haproxy-base.cfg`.
- HAProxy loads `/etc/haproxy/haproxy.cfg`, which only Fusebox writes:
  `Fusebox.HAProxy.assemble_and_reload` builds it from the base and the
  per-service snippets in `services.d`.
- The role's `Reload haproxy` handler, and the certbot deploy hook, run a plain
  `systemctl reload haproxy`. Nothing reassembles, so HAProxy reloads the old
  assembled file:
  - the base change (the mount block) is missing;
  - server addresses Fusebox had since changed are back to their old values.
    Fusebox's B-979 drift check then repaired them over the runtime socket,
    hence the ~20 s DOWN.

Seen on the install: assembled `haproxy.cfg` from 07:41, base from 08:07/08:09,
no `paths.map` in the running config. A `fusebox-ctl eval
"Fusebox.HAProxy.assemble_and_reload()"` at 09:09 brought the mount block live
with no B-979 repair afterwards.

## Fix: every reload that Ansible or certbot starts goes through Fusebox

- New script `/usr/local/sbin/haproxy-reassemble` (role template, root 0755).
  It runs `fusebox-ctl eval "Fusebox.HAProxy.assemble_and_reload(force: true)"`.
  That reassembles from the current base and snippets, validates, saves the
  server state, and reloads. `force: true` because some changes do not alter
  the assembled text (certificates, the Cloudflare ranges file).
  - `fusebox-ctl` not installed (a fresh host: the haproxy role runs before the
    fusebox role): plain `systemctl reload haproxy`, as today, with a note on
    stderr.
  - Fusebox present but the call fails, times out or returns anything other than
    `:ok`: exit 1 with the reason. No fallback: a plain reload would load the
    stale file, which is the bug.
- The role's `Reload haproxy` handler runs the script.
- The base config task notifies `Reload haproxy`. Today it notifies nothing, so
  a base-only change was not even reloaded.
- The certbot deploy hook runs the script instead of `systemctl reload`. A
  failure is logged and the hook still distributes the certificate to the peers.
- The mariadb, meilisearch and redis roles already call
  `assemble_and_reload()` and are left as they are.
- Docs: `docs/infrastructure.md`. Reload HAProxy with the script (or
  `fusebox-ctl eval`), never with `systemctl reload` by hand.

Not done here: Fusebox reassembling by itself when `haproxy-base.cfg` changes
(an mtime watch). With the handler fixed it would only cover hand edits, which
the hosts do not get.

## Tests first

- The handler runs `/usr/local/sbin/haproxy-reassemble`.
- The base config task notifies `Reload haproxy`.
- The role installs the script before any task that notifies the handler.
- The certbot hook calls the script and has no `systemctl reload haproxy`.
- Script, with stand-ins for `fusebox-ctl` and `systemctl` (both overridable by
  env for the test):
  - `:ok`: exit 0, no systemctl call, and it was called with `force: true`;
  - ctl missing: `systemctl reload haproxy`, exit 0;
  - an error result, a failing ctl and a hang past the timeout: exit 1 and no
    systemctl call.

## Rollout

Core only; Fusebox needs no change (the companion host PR only stops a non-dump
answer being written to the state file). After the release, the haproxy play
installs the script and the new handler.
