defmodule OpsCenter.Insight.MetricAnomalyPsiTest do
  @moduledoc """
  B-2745: PSI rides the 1/min replica-usage snapshot, and the anomaly
  detector baselines it like any host metric series. Regression for the
  deferred B-2483 piece.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.ReplicaUsageSample
  alias OpsCenter.Factory
  alias OpsCenter.Insight.MetricAnomaly

  require Ash.Query

  test "a sustained PSI deviation on a replica emits a metric_anomaly signal naming the project" do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    server = Factory.create!(:server, %{name: "serverPSI", hostname: "serverPSI"})
    project = Factory.create!(:project, %{slug: "psi_fixture", database_name: "psi_fixture_db"})

    # 80 flat samples (median 1.0), then 3 sustained high ones.
    for i <- 1..80 do
      ReplicaUsageSample.create!(
        %{
          project_id: project.id,
          server_id: server.id,
          placement_name: "default",
          sampled_at: DateTime.shift(now, minute: -i),
          psi_mem_some_avg10: 1.0
        },
        authorize?: false
      )
    end

    for {min_ago, v} <- [{2, 8.0}, {1, 8.5}, {0, 9.0}] do
      ReplicaUsageSample.create!(
        %{
          project_id: project.id,
          server_id: server.id,
          placement_name: "default",
          sampled_at: DateTime.shift(now, minute: -min_ago),
          psi_mem_some_avg10: v
        },
        authorize?: false
      )
    end

    series = MetricAnomaly.series(now)

    psi_key =
      Enum.find(Map.keys(series), fn {id, _name, type, _r} ->
        id == server.id and type == :psi_mem
      end)

    assert psi_key, "expected a psi_mem series, got: #{inspect(Map.keys(series))}"
    # 81 = 80 distinct minutes; the tail rows overwrite the two same-minute
    # flat rows (the (replica, minute) identity), which is exactly the
    # sustained tail the detector tests.
    assert length(series[psi_key]) == 81

    assert %{project: "psi_fixture"} = List.last(series[psi_key])

    dev = MetricAnomaly.deviation?(series[psi_key])
    assert dev.value == 9.0

    # End to end through the scan: the signal carries server + project.
    assert count = MetricAnomaly.scan(now)
    assert count >= 1

    assert {:ok, [sig]} =
             OpsCenter.Insight.Signal
             |> Ash.Query.filter(kind == :metric_anomaly)
             |> Ash.read(authorize?: false)

    assert sig.facts["metric_type"] == "psi_mem"
    assert "server:serverPSI" in sig.entities
    assert "project:psi_fixture" in sig.entities
  end
end
