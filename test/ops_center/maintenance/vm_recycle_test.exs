defmodule OpsCenter.Maintenance.VmRecycleTest do
  @moduledoc """
  B-1609 — a one-VM recycle as an approved agent action: the pure fence matrix,
  plus the gatherer against real rows (so a renamed key cannot make every
  recycle read as "no healthy peer" — or worse, as safe).
  """

  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory
  alias OpsCenter.Maintenance.VmRecycle

  @now ~U[2026-09-27 12:00:00Z]

  defp facts(overrides \\ %{}) do
    Map.merge(
      %{
        project: %{deploy_strategy: :self_deploy},
        intent: %{paused: false},
        server: "server4",
        replicas: [
          %{server: "server4", health: :ok, last_heartbeat_at: @now},
          %{server: "server5", health: :ok, last_heartbeat_at: @now}
        ],
        open_swaps: 0,
        recent_recycles: 0,
        now: @now
      },
      overrides
    )
  end

  describe "decide/1" do
    test "passes with a healthy peer on another server" do
      assert :ok = VmRecycle.decide(facts())
    end

    test "refuses bare metal" do
      assert {:error, :bare_metal_has_no_vm} =
               VmRecycle.decide(facts(%{project: %{deploy_strategy: :bare_metal}}))
    end

    test "refuses a paused project" do
      assert {:error, :project_paused} = VmRecycle.decide(facts(%{intent: %{paused: true}}))
    end

    test "refuses while a swap is in flight" do
      assert {:error, :swap_in_flight} = VmRecycle.decide(facts(%{open_swaps: 1}))
    end

    test "refuses when there is no replica on the server" do
      assert {:error, {:no_replica_on_server, "server7"}} =
               VmRecycle.decide(facts(%{server: "server7"}))
    end

    test "refuses several placements on the server (which one would stop is ambiguous)" do
      replicas = [
        %{server: "server4", health: :ok, last_heartbeat_at: @now},
        %{server: "server4", health: :ok, last_heartbeat_at: @now},
        %{server: "server5", health: :ok, last_heartbeat_at: @now}
      ]

      assert {:error, {:ambiguous_placements_on_server, 2}} =
               VmRecycle.decide(facts(%{replicas: replicas}))
    end

    test "refuses a HEALTHY single-homed project (no peer)" do
      replicas = [%{server: "server4", health: :ok, last_heartbeat_at: @now}]
      assert {:error, :no_healthy_peer} = VmRecycle.decide(facts(%{replicas: replicas}))
    end

    test "allows a single-homed project whose only replica is already down (2026-10-07)" do
      # build_agent on server6 alone: down either way, a recycle takes nothing further down.
      stale = [
        %{server: "server4", health: :ok, last_heartbeat_at: DateTime.shift(@now, minute: -15)}
      ]

      down = [%{server: "server4", health: :down, last_heartbeat_at: nil}]

      assert :ok = VmRecycle.decide(facts(%{replicas: stale}))
      assert :ok = VmRecycle.decide(facts(%{replicas: down}))
    end

    test "refuses when the peer is unhealthy or its heartbeat is stale" do
      degraded = [
        %{server: "server4", health: :ok, last_heartbeat_at: @now},
        %{server: "server5", health: :degraded, last_heartbeat_at: @now}
      ]

      stale = [
        %{server: "server4", health: :ok, last_heartbeat_at: @now},
        %{server: "server5", health: :ok, last_heartbeat_at: DateTime.shift(@now, minute: -10)}
      ]

      assert {:error, :no_healthy_peer} = VmRecycle.decide(facts(%{replicas: degraded}))
      assert {:error, :no_healthy_peer} = VmRecycle.decide(facts(%{replicas: stale}))
    end

    test "the recycled replica's own health does not count as the peer" do
      replicas = [
        %{server: "server4", health: :ok, last_heartbeat_at: @now},
        %{server: "server5", health: :down, last_heartbeat_at: nil}
      ]

      assert {:error, :no_healthy_peer} = VmRecycle.decide(facts(%{replicas: replicas}))
    end

    test "refuses inside the cooldown" do
      assert {:error, :recycled_recently} = VmRecycle.decide(facts(%{recent_recycles: 1}))
    end
  end

  describe "recycle/3 against real rows" do
    defp replica!(project, server, attrs) do
      ReplicaState
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            project_id: project.id,
            server_id: server.id,
            observed_version: String.duplicate("a", 64),
            health: :ok,
            last_heartbeat_at: DateTime.utc_now()
          },
          attrs
        ),
        authorize?: false
      )
      |> Ash.create!()
    end

    defp capture_recycle do
      test_pid = self()

      fn slug, server ->
        send(test_pid, {:recycle, slug, server})
        {:ok, "recycled"}
      end
    end

    test "recycles when a healthy peer exists on another server" do
      project = Factory.create!(:project, %{slug: "vr-#{System.unique_integer([:positive])}"})
      s1 = Factory.create!(:server)
      s2 = Factory.create!(:server)
      replica!(project, s1, %{})
      replica!(project, s2, %{})

      assert {:ok, "recycled"} =
               VmRecycle.recycle(project.slug, s1.name, recycle: capture_recycle())

      assert_received {:recycle, slug, name}
      assert slug == project.slug and name == s1.name
    end

    test "refuses (and does not act) when the peer is down" do
      project = Factory.create!(:project, %{slug: "vr-#{System.unique_integer([:positive])}"})
      s1 = Factory.create!(:server)
      s2 = Factory.create!(:server)
      replica!(project, s1, %{})
      replica!(project, s2, %{health: :down})

      assert {:error, :no_healthy_peer} =
               VmRecycle.recycle(project.slug, s1.name, recycle: capture_recycle())

      refute_received {:recycle, _, _}
    end

    test "unknown project and server are named refusals" do
      assert {:error, {:unknown_project, "nope"}} = VmRecycle.recycle("nope", "server4")

      project = Factory.create!(:project, %{slug: "vr-#{System.unique_integer([:positive])}"})
      assert {:error, {:unknown_server, "server99"}} = VmRecycle.recycle(project.slug, "server99")
    end
  end
end
