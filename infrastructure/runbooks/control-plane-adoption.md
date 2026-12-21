# Hand the control plane to the reconciler

After bootstrap the control plane (`ops_center`) runs from the env file that
`sync-ops-center-env.yml` renders, its VMs are kept alive by the host agent's
watchdog, and its project is paused. Adoption moves those settings into
OpsCenter and lets the reconciler deploy the control plane like every other
project: one host at a time, new VM next to the old one, old VM reaped only
once the new one is healthy and in HAProxy.

## Before you start

- The host agents are adopted (`host-agent-adoption.md`) and run 1.1.7 or
  later. Older agents leave a rolled-back version in the watchdog's env file.
- Every control-plane host has a replica row: the host-agent heartbeat reports
  the watchdog's VMs even while the project is paused. Check
  `ReplicaState.for_project(<ops_center id>)` lists one row per host.
- The builder has built `ops_center` at a release tag **newer than the one
  running**, and the artifact is on every control-plane host. The first
  takeover must be a version change: with the running version the reconciler
  rewrites the env inside the running VMs (`apply_config`) with cluster
  addresses they do not hold. `adopt_control_plane/1` refuses that case.
- No backup restore is in progress, and both control-plane nodes are healthy.

## 1. Prepare (restarts nothing)

From inside a control-plane VM
(`set -a; . /etc/app.env; set +a; /opt/app/bin/ops_center rpc ...`):

```elixir
OpsCenter.Release.Bootstrap.prepare_control_plane(servers: ["server1", "server2"])
```

It moves what the running env holds into OpsCenter, reading values from that
node's own environment so they never leave the server:

- secrets go into the secret store and are bound to the project (env file
  delivery); a stored secret with a different value is never overwritten,
- the public host name (`PHX_HOST` → domain), the cluster overlay
  (`network_id`, default 1), the hosts and the release cookie go into the
  project row; network pools are planned for the hosts,
- plain settings (`FLEET_SERVERS`, SSH key paths) go into project config.

Per-host pins that only repeat the address plan (`FC_HOST_<server>`,
`FUSEBOX_MGMT_IP_<server>`) and legacy keys (`PEER_SERVER_IP`,
`FC_DEFAULT_HOST`) are listed as `dropped`. The report must end with
`still missing: nothing`. It is safe to run again.

Check the result by name: for each host, the keys of
`EnvBuilder.build_map(project, "<server>")` should cover the running env
except the dropped keys, `ARTIFACT_HASH` and `CONFIG_HASH`. Values that are
expected to change: `CLUSTER_IP`, `RELEASE_NODE`, `CLUSTER_NODES` (now
`ops_center_<hash>@10.10.<network_id>.<octet>`), `VICTORIALOGS_URL` (the
host's bridge gateway).

## 2. Adopt

```elixir
OpsCenter.Release.Bootstrap.adopt_control_plane(
  servers: ["server1", "server2"],
  artifact_hash: "<sha256 of the ready, newer ops_center build>"
)
```

Then watch, from the public endpoint and `fusebox-ctl list` on each host:

1. The first host starts `ops-center-<new hash>` on a pool address next to the
   old VM, waits for health, swings HAProxy, drains and reaps the old VM.
2. Only then does the second host do the same.

While the two hosts run different versions the old and new nodes do not
cluster (their node names differ); this lasts until the second host has
swapped. The public endpoint stays up throughout.

From now on the reconciler writes the env file. Set
`ops_center_reconciler_managed: true` in the inventory (compute group) and
remove `ops_center_artifact_hash`: `sync-ops-center-env.yml` then refuses to
run, so it cannot overwrite the reconciler's env file with the bootstrap one.

## Rollback

- A failed swap rolls itself back: the new VM is stopped, the old one keeps
  serving, and the host agent puts the previous env file back.
- To stop the reconciler from acting: pause the project
  (`ProjectIntent.pause(<ops_center id>)`). Running VMs keep running; the
  watchdog restarts the version named in each host's env file if a VM dies.
