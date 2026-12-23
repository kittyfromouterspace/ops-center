# B-5179 (core): which VMs send their console to the log store

Fusebox now keeps a VM's serial console on the host unless the control plane
asks for it (host PR: per-VM `console_logs` deploy option). This side decides.

Measured on one fleet after v1.1.29 (counts only): BEAM projects (phoenix,
otp) ship their own logs, and 83-93 % of their console lines were copies.
A Laravel project shipped nothing of its own: the console is its only path.

## Change

- `Actuators.Fusebox.console_logs?/1`: `project.config["console_logs"]`
  (true/false, "on"/"off") wins; otherwise by stack: `:phoenix`/`:otp` off,
  every other stack on.
- `deploy_opts` sends `console_logs:`; docs/profiles.md gets the column.

Takes effect at each VM's next start. Tests first for the default table and
the override.

## Three modes (owner, 2026-12-23)

"Off" for BEAM stacks also dropped kernel, start-script and crash output
that exists only on the console. `console_logs/1` now returns `:all`,
`:system` (all but the app's own logger lines) or `:off`: phoenix/otp
default to `:system`, every other stack to `:all`; `config["console_logs"]`
("all"/"system"/"off", true/false) wins.
