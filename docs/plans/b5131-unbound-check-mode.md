# B-5131: the unbound role survives `--check` on a host without unbound

## Problem

`ansible-playbook site.yml --check` fails in `roles/unbound` on a host that
has no unbound yet: "Could not find the requested service unbound". In check
mode apt only simulates the install, so the unit does not exist when the
systemd tasks run ("Enable and start unbound", and the `restart unbound`
handler). That blocks a full dry run on a fresh host.

## Change

- Register the install (`unbound_pkg`) and set
  `unbound_install_simulated: ansible_check_mode and unbound_pkg is changed`.
- Skip the systemd tasks on unbound itself (start/enable and the restart
  handler) while the install is only simulated, and print what a real run
  would do instead.
- The "our config is in place?" probe is read-only, so it runs in check mode
  too (`check_mode: false`): it then reports the real state instead of being
  skipped without an `rc`.

A real run and `--check` on a host that already has unbound behave as before.

## Tests (first)

`test/infrastructure/unbound_role_test.exs`: the install is registered, the
start task and the handler carry the simulated-install guard, the probe
runs in check mode, and a check-mode-only notice exists.
