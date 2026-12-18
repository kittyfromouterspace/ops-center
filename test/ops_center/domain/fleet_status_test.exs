defmodule OpsCenter.Domain.FleetStatusTest do
  @moduledoc """
  B-350: cluster_status (Patroni HA topology) read action. The other FleetStatus
  actions (B-320) hit live tables/VL and are covered by prod verification; here we
  pin the cluster_status contract — graceful degradation + fleet-operator read policy (B-4846).
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.FleetStatus
  alias OpsCenter.Factory

  defp run(action, actor) do
    FleetStatus
    |> Ash.ActionInput.for_action(action, %{}, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  describe "cluster_status" do
    test "degrades gracefully (no crash) when no Patroni member is reachable" do
      # Empty endpoint list = the no-reachable-member path, exercised without
      # any network I/O.
      Application.put_env(:ops_center, :patroni_rest_endpoints, [])
      on_exit(fn -> Application.delete_env(:ops_center, :patroni_rest_endpoints) end)

      actor = Factory.create!(:admin)

      assert {:ok, result} = run(:cluster_status, actor)
      assert is_map(result)
      assert result["members"] == []
      assert result["error"] =~ "no Patroni member reachable"
    end

    test "is readable by a fleet operator only (B-4846), denied without an actor" do
      Application.put_env(:ops_center, :patroni_rest_endpoints, [])
      on_exit(fn -> Application.delete_env(:ops_center, :patroni_rest_endpoints) end)

      assert {:ok, _} = run(:cluster_status, Factory.create!(:admin))
      assert {:error, %Forbidden{}} = run(:cluster_status, Factory.create!(:user))
      assert {:error, %Forbidden{}} = run(:cluster_status, nil)
    end
  end

  describe "deploy_status (B-720)" do
    alias OpsCenter.Domain.Placement
    alias OpsCenter.Domain.ProjectIntent
    alias OpsCenter.Domain.ReplicaState

    test "a pinned placement converges against its OWN pin, not the project intent" do
      project = Factory.create!(:project)
      server = Factory.create!(:server, %{name: "server6"})

      Ash.Seed.seed!(ProjectIntent, %{
        project_id: project.id,
        desired_version: "rolling000000aaaa",
        version_pinned: false
      })

      Placement.upsert!(
        %{
          project_id: project.id,
          server_name: "server6",
          name: "build",
          desired_version: "pinnedbuild0bbbb",
          version_pinned: true
        },
        authorize?: false
      )

      Ash.Seed.seed!(ReplicaState, %{
        project_id: project.id,
        server_id: server.id,
        placement_name: "build",
        observed_version: "pinnedbuild0bbbb",
        health: :ok,
        last_heartbeat_at: DateTime.utc_now()
      })

      assert {:ok, rows} = run(:deploy_status, Factory.create!(:admin))
      row = Enum.find(rows, &(&1["project"] == project.slug))

      assert row["placement_name"] == "build"
      assert row["desired_version"] == "pinnedbuild0"
      assert row["pinned"] == true
      assert row["converged"] == true
    end
  end
end
