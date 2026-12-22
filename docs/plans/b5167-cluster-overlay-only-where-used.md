# B-5167: give a project the cluster overlay only where it is used

## Problem

In Ansible mode (`AnsibleDatabases.mode() == :ansible`) `ProvisionWorker`
allocates a `network_id` for every project and runs no host step. The
per-project VXLAN bridge (`br-<slug>`) exists only when the installation
declares it in its inventory (`fusebox_cluster_bridges` per host, plus the
project's `network_id` and `cluster_bridge_name` in group_vars) and runs the
fusebox role or `setup-cluster-networks.yml`. Nothing tells the installation
to do that. The actuator then passes `br-<slug>` to fusebox, which fails to
attach the VM's tap to a bridge that does not exist, and the VM never starts.

The overlay carries BEAM distribution only. EnvBuilder builds cluster
settings only for `:phoenix` and `:otp`, and HAProxy routes to the overlay
address only when `use_cluster_ip` is true. A Laravel, Node, Flask or static
project gets nothing from the overlay; the tap is only a way to fail.

## Change

1. `Project.cluster_overlay?/1`: true for `:phoenix` / `:otp` and for any
   project with `use_cluster_ip: true`; false for the other stacks. A map
   without `:stack` keeps today's answer (true), so callers that pass partial
   maps do not change.
2. `Project.cluster_bridge/1` returns nil when `cluster_overlay?/1` is false,
   and the fusebox actuator passes `cluster_ip` only when there is a bridge.
   A project that was given a `network_id` it does not use (ngalso Space)
   starts without a data change.
3. `ProvisionWorker.provision_ansible/2` sets `network_id` only for projects
   that use the overlay (keeping an existing one), and clears it for the
   others. For a project that gets one, the completion log names the bridge,
   the per-host addresses and the playbook the installation must run.

The fusebox side (a missing bridge returns a clear error instead of crashing
the VM process) is in ops-center-host, coordinated with B-5166, which changes
the same module.

## Tests

- `cluster_overlay?/1` and `cluster_bridge/1` per stack, `use_cluster_ip`.
- Actuator start options: no `cluster_bridge` / `cluster_ip` for a laravel
  project with a `network_id`; unchanged for phoenix.
- Ansible-mode worker: a static or laravel project ends with `network_id`
  nil, also when it had one; a phoenix project still gets one.
