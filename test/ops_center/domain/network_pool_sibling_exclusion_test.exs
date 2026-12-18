defmodule OpsCenter.Domain.NetworkPoolSiblingExclusionTest do
  @moduledoc """
  B-780: a new VM must never derive onto the address its own predecessor is
  still serving from.

  The module's own docs promise it:

  > During a swap, old and new VMs coexist on different IPs until the old is
  > reaped.

  Nothing enforced it. `reserved_ips/1` excludes only OTHER projects' *static*
  addresses, so within a project the derivation was free to land on an address
  one of its own running VMs already held — a 1-in-`pool_size` chance per swap,
  and `pool_size` is 6 for most projects on most servers.

  Observed in production 2026-07-29 on server4: `ops-center-23da0140e990` and
  `ops-center-03688e12f3fc` were both configured with `172.20.4.52` (in both
  `recovery.json` files), and the incoming VM won the ARP — so the OLD replica,
  the one blue-green exists to keep serving, went unreachable at its own address
  while still running and still expected to serve.

  These tests drive `outgoing_sibling_ips/3` directly: it is the pure-ish half
  that decides what gets excluded, and it is where the bug lived.
  """
  use OpsCenter.DataCase, async: false

  import OpsCenter.Factory

  alias OpsCenter.Domain.NetworkPool
  alias OpsCenter.Domain.ReplicaState

  @old_version String.duplicate("a", 64)
  @new_version String.duplicate("b", 64)
  @held_ip "172.20.4.52"

  defp replica!(project, server, placement, version, ip) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: project.id,
        server_id: server.id,
        placement_name: placement,
        observed_version: version,
        observed_ip: ip,
        health: :ok,
        vm_name: "vm-#{placement}-#{String.slice(version, 0, 8)}"
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  setup do
    project = create!(:project, %{slug: "np-#{System.unique_integer([:positive])}"})
    server = create!(:server, %{name: "np-srv-#{System.unique_integer([:positive])}"})
    %{project: project, server: server}
  end

  test "the OUTGOING VM's address is excluded from the incoming VM's candidates",
       %{project: project, server: server} do
    replica!(project, server, "default", @old_version, @held_ip)

    excluded = NetworkPool.outgoing_sibling_ips(project.id, server.id, @new_version)

    assert MapSet.member?(excluded, @held_ip),
           "the address a still-running predecessor holds must not be offered to the incoming VM"
  end

  test "a VM's OWN address is NOT excluded from itself — idempotent restart keeps its IP",
       %{project: project, server: server} do
    # §3.4.1: re-invoking a phase must be a no-op. If a restart at the same hash
    # excluded its own address it would move IP on every retry, which is worse
    # than the bug being fixed.
    replica!(project, server, "default", @old_version, @held_ip)

    excluded = NetworkPool.outgoing_sibling_ips(project.id, server.id, @old_version)

    refute MapSet.member?(excluded, @held_ip),
           "a VM re-deriving at its own version must keep its own address"
  end

  test "tolerates short/long hash forms on either side", %{project: project, server: server} do
    replica!(project, server, "default", @old_version, @held_ip)

    short = String.slice(@old_version, 0, 12)

    refute MapSet.member?(
             NetworkPool.outgoing_sibling_ips(project.id, server.id, short),
             @held_ip
           ),
           "a 12-char prefix of the same version must not read as a different version"
  end

  test "co-located siblings on other versions are all excluded", %{
    project: project,
    server: server
  } do
    # example_app runs web + ingest on one host; both outgoing addresses must be
    # off the table for an incoming VM.
    replica!(project, server, "default", @old_version, "172.20.4.65")
    replica!(project, server, "ingest", @old_version, "172.20.4.68")

    excluded = NetworkPool.outgoing_sibling_ips(project.id, server.id, @new_version)

    assert MapSet.member?(excluded, "172.20.4.65")
    assert MapSet.member?(excluded, "172.20.4.68")
  end

  test "another SERVER's replicas are not excluded — pools are per-server", %{
    project: project,
    server: server
  } do
    other = create!(:server, %{name: "np-other-#{System.unique_integer([:positive])}"})
    replica!(project, other, "default", @old_version, "172.20.5.52")

    excluded = NetworkPool.outgoing_sibling_ips(project.id, server.id, @new_version)

    assert MapSet.size(excluded) == 0,
           "a replica on a different server shares no address space and must not constrain this pool"
  end

  test "no replicas at all yields no exclusions rather than raising", %{
    project: project,
    server: server
  } do
    assert project.id
           |> NetworkPool.outgoing_sibling_ips(server.id, @new_version)
           |> MapSet.size() == 0
  end
end
