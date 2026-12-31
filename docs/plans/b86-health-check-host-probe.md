# B-86: the health row passes when the host probe says the app answers

## Problem

`OpsCenter.Jobs.HealthChecker` asks one replica per project for its health
path, directly from the control-plane VM to `observed_ip:port`. On the first
install the rows of three healthy apps flipped between critical
(`Connection failed: ... :timeout`) and passing from minute to minute, while
the replicas were converged, the host probe read `ok` and the edge backends
were up.

The direct path is not always open. When the replica runs on the same host as
the control-plane VM doing the probe, the frames go guest to guest on the
shared bridge and pass `table bridge guest_l2` (role `nftables`). That table
lets the control plane reach other guests only on
`nftables_guest_l2_app_ports` (default `4000, 4001`). An app on another port
(the static, Laravel and Node profiles use 8080 and 3000) never sees the SYN,
and the probe times out. A replica on another host is reached over the mesh
and answers. Which replica is asked depends on heartbeat order, and which
control-plane VM asks depends on who takes the job, so the row is red about
half the time.

A row that is red on a healthy app is skipped by everyone, and it puts false
bad samples into the availability SLI.

## What already exists

The host agent probes every local VM's app from the host, over the bridge, on
the VM's own `PORT` (`Fusebox.AppLivenessProbe`). The firewall always allows
that path. The reading arrives on the pump heartbeat as
`ReplicaState.app_probe_status` (`ok`, `http_error`, `unreachable`, `no_ip`)
with `app_probe_at`. `OpsCenter.Domain.AppReachability` defines how long a
reading counts as current (180 s).

## Fix

In `HealthChecker`, when the direct request fails at connection level
(`{:error, reason}`: timeout, refused, no route):

- if the same replica has a current host probe reading of `ok`, the row is
  `:passing`. The output says that the host probe answered and that the
  direct request failed, with the reason. `metadata` carries
  `"source" => "host_probe"`. There is no response time.
- otherwise the row stays `:critical`, as today. The output adds the host
  probe reading when there is a current one.

Nothing else changes: a direct answer (2xx, 503, other status) is still used
as it is, and it still carries the app's own health body.

Only the probed replica's own reading counts. Another replica's `ok` says
nothing about this one.

## Tests (first)

`test/ops_center/jobs/health_checker_host_probe_test.exs`, through
`perform/1` with a replica whose address refuses connections:

1. direct fails, host probe `ok` 30 s ago: row `:passing`, output names the
   host probe, metadata source `host_probe`.
2. direct fails, host probe `unreachable`: row `:critical`.
3. direct fails, host probe `ok` but 10 minutes old: row `:critical`.
4. direct fails, no host probe reading: row `:critical` (unchanged
   behaviour).

## Not in this change

- The firewall's fixed port list. The control plane also sends cron runs to
  replicas directly, so that list needs its own answer (follow-up ticket).
- An alert when an app stops answering (B-87).
