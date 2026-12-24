defmodule OpsCenter.Domain.FleetStatusTest do
  @moduledoc """
  B-350: cluster_status (Patroni HA topology) read action. The other FleetStatus
  actions (B-320) hit live tables/VL and are covered by prod verification; here we
  pin the cluster_status contract — graceful degradation + fleet-operator read policy (B-4846).
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.FleetStatus
  alias OpsCenter.Domain.ReleaseCandidate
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

    test "B-5112: a converged row says what is on its way, and nothing when nothing is" do
      project = Factory.create!(:project)
      quiet = Factory.create!(:project)
      server = Factory.create!(:server, %{name: "server7"})

      for p <- [project, quiet] do
        Ash.Seed.seed!(ProjectIntent, %{project_id: p.id, desired_version: "old000000000aaaa"})

        Ash.Seed.seed!(ReplicaState, %{
          project_id: p.id,
          server_id: server.id,
          observed_version: "old000000000aaaa",
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        })
      end

      %{version: "v9.9.4", tags: %{}}
      |> ReleaseCandidate.discover!(authorize?: false)
      |> ReleaseCandidate.record!(
        %{state: :awaiting_approval, artifacts: %{project.slug => "new"}},
        authorize?: false
      )

      assert {:ok, rows} = run(:deploy_status, Factory.create!(:admin))
      row = Enum.find(rows, &(&1["project"] == project.slug))
      quiet_row = Enum.find(rows, &(&1["project"] == quiet.slug))

      assert row["converged"] == true
      assert row["pending"] == "release v9.9.4 awaiting approval"
      assert quiet_row["pending"] == nil
    end

    test "B-38: a converged replica says whether its app is reachable" do
      project = Factory.create!(:project)
      server = Factory.create!(:server, %{name: "server8"})
      other = Factory.create!(:server, %{name: "server9"})
      now = DateTime.utc_now()

      Ash.Seed.seed!(ProjectIntent, %{project_id: project.id, desired_version: "v1000000000aaaa"})

      # The 2026-12-23 shape: VM up, version converged, app never reported, probe has no IP.
      Ash.Seed.seed!(ReplicaState, %{
        project_id: project.id,
        server_id: server.id,
        observed_version: "v1000000000aaaa",
        health: :ok,
        last_heartbeat_at: now,
        app_probe_status: "no_ip",
        app_probe_at: now
      })

      Ash.Seed.seed!(ReplicaState, %{
        project_id: project.id,
        server_id: other.id,
        observed_version: "v1000000000aaaa",
        health: :ok,
        last_heartbeat_at: now,
        app_last_heartbeat_at: now
      })

      assert {:ok, rows} = run(:deploy_status, Factory.create!(:admin))
      rows = Enum.filter(rows, &(&1["project"] == project.slug))
      dead = Enum.find(rows, &(&1["server"] == "server8"))
      live = Enum.find(rows, &(&1["server"] == "server9"))

      assert dead["converged"] == true
      assert dead["app_reachable"] == false
      assert dead["app_probe_status"] == "no_ip"
      assert dead["app_last_heartbeat_at"] == nil

      assert live["app_reachable"] == true
      assert is_binary(live["app_last_heartbeat_at"])
    end
  end
end
