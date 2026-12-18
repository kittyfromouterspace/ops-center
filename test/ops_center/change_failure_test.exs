defmodule OpsCenter.ChangeFailureTest do
  use ExUnit.Case, async: true

  alias OpsCenter.ChangeFailure

  @t0 ~U[2026-10-01 10:00:00Z]

  defp at(hours), do: DateTime.shift(@t0, hour: hours)

  defp swap(project, version, outcome, start_h, end_h) do
    %{
      project: project,
      version: version,
      outcome: outcome,
      started_at: at(start_h),
      ended_at: at(end_h)
    }
  end

  defp artifact(hash, paths, tickets \\ nil),
    do: %{
      hash: hash,
      source_ref: "ref-#{hash}",
      source_ref_from: "from-#{hash}",
      commit_count: 2,
      changed_paths: paths,
      tickets: tickets
    }

  defp incident(id, scope, hours), do: %{id: id, scope_key: scope, opened_at: at(hours), severity: "critical"}

  test "counts a rollback and a post-deploy incident as failures, with their commit ranges" do
    # Arrange: three deploys of example_app, two servers each for v1
    swaps = [
      swap("example_app", "v1", :converged, 0, 1),
      swap("example_app", "v1", :converged, 0, 2),
      swap("example_app", "v2", :rolled_back, 10, 11),
      swap("example_app", "v3", :converged, 20, 21)
    ]

    artifacts = [
      artifact("v1", ["lib/example_app/a.ex"]),
      artifact("v2", ["priv/repo/migrations/1.exs", "lib/example_app/b.ex"]),
      artifact("v3", ["lib/example_app/lakehouse/gold.ex"])
    ]

    incidents = [incident("i-1", "example_app", 25), incident("other", "ops_center", 22)]

    # Act
    %{"projects" => [report]} =
      ChangeFailure.compute(swaps, artifacts, incidents, window_hours: 24)

    # Assert
    assert report["project"] == "example_app"
    assert report["deploys"] == 3
    assert report["failed"] == 2
    assert report["change_failure_rate"] == 0.667

    assert [
             %{"version" => "v2", "reason" => "rolled_back"},
             %{"version" => "v3", "reason" => "incident_within_window", "incidents" => ["i-1"]}
           ] =
             Enum.map(report["failures"], &Map.take(&1, ["version", "reason", "incidents"]))

    assert %{"source_ref" => "ref-v2", "source_ref_from" => "from-v2"} = hd(report["failures"])
    assert %{"path" => "lib/example_app", "failed_deploys" => 2} = hd(report["top_failed_paths"])
  end

  test "an incident after the next deploy started counts against that deploy, not the earlier one" do
    swaps = [swap("blog", "v1", :converged, 0, 1), swap("blog", "v2", :converged, 5, 6)]
    incidents = [incident("i-1", "blog", 7)]

    %{"projects" => [report]} = ChangeFailure.compute(swaps, [], incidents)

    assert [%{"version" => "v2", "incidents" => ["i-1"]}] = report["failures"]
  end

  test "an incident outside the window does not count" do
    swaps = [swap("blog", "v1", :converged, 0, 1)]

    %{"projects" => [report]} =
      ChangeFailure.compute(swaps, [], [incident("late", "blog", 40)], window_hours: 24)

    assert report["failed"] == 0
    assert report["change_failure_rate"] == 0.0
  end

  describe "rollbacks judged per server (B-2251)" do
    defp on(swap, server), do: Map.put(swap, :server, server)

    test "a rollback the next attempt on that server healed is transient, not a failure" do
      # coding_agent 71d08f0f907a, 2026-10-24: server5 failed its first health
      # check, rolled back, went live two minutes later; server7 converged.
      swaps = [
        "coding_agent" |> swap("v1", :rolled_back, 0, 1) |> on("s5"),
        "coding_agent" |> swap("v1", :converged, 2, 3) |> on("s5"),
        "coding_agent" |> swap("v1", :converged, 0, 1) |> on("s7")
      ]

      %{"projects" => [report]} = ChangeFailure.compute(swaps, [], [])

      assert report["deploys"] == 1
      assert report["failed"] == 0
      assert report["transient_rollbacks"] == 1
    end

    test "a ledger-closed attempt that reached drain heals the rollback too" do
      swaps = [
        "coding_agent" |> swap("v1", :rolled_back, 0, 1) |> on("s5"),
        "coding_agent" |> swap("v1", :served, 2, 3) |> on("s5")
      ]

      %{"projects" => [report]} = ChangeFailure.compute(swaps, [], [])
      assert report["failed"] == 0
      assert report["transient_rollbacks"] == 1
      assert report["failures"] == []
    end

    test "a rollback that is a server's last word still fails the deploy" do
      swaps = [
        "coding_agent" |> swap("v1", :converged, 0, 1) |> on("s7"),
        "coding_agent" |> swap("v1", :converged, 0, 1) |> on("s5"),
        "coding_agent" |> swap("v1", :rolled_back, 2, 3) |> on("s5")
      ]

      %{"projects" => [report]} = ChangeFailure.compute(swaps, [], [])
      assert report["failed"] == 1
      assert report["transient_rollbacks"] == 0
    end

    test "swap_outcome/2 counts an abandon only once the new VM served" do
      assert ChangeFailure.swap_outcome("abandoned", "swap_drain") == :served
      assert ChangeFailure.swap_outcome("abandoned", "swap_reap_old") == :served
      assert ChangeFailure.swap_outcome("abandoned", "swap_health_check_new") == nil
      assert ChangeFailure.swap_outcome("rolled_back", "swap_rollback") == :rolled_back
      assert ChangeFailure.swap_outcome("converged", nil) == :converged
    end
  end

  test "failures carry their tickets and top_failed_tickets ranks them (B-2021)" do
    # Arrange
    swaps = [
      swap("ops_center", "v1", :rolled_back, 0, 1),
      swap("ops_center", "v2", :rolled_back, 5, 6),
      swap("ops_center", "v3", :converged, 10, 11)
    ]

    artifacts = [
      artifact("v1", ["lib/a.ex"], ["B-10", "B-12"]),
      artifact("v2", ["lib/b.ex"], ["B-12"]),
      artifact("v3", ["lib/c.ex"], ["B-99"])
    ]

    # Act
    %{"projects" => [report]} = ChangeFailure.compute(swaps, artifacts, [])

    # Assert
    assert Enum.map(report["failures"], & &1["tickets"]) == [["B-10", "B-12"], ["B-12"]]

    assert report["top_failed_tickets"] == [
             %{"ticket" => "B-12", "failed_deploys" => 2},
             %{"ticket" => "B-10", "failed_deploys" => 1}
           ]
  end
end
