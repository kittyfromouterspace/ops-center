defmodule OpsCenter.Jobs.MetricsDownsampleTest do
  @moduledoc """
  B-2567: metric rows older than 7 days fold into one row per series per hour
  (the average, with samples and max in labels); newer rows are untouched, and
  a re-run is a no-op. Readers of the latest value only read the last 15 min.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Metric
  alias OpsCenter.Domain.MetricHelpers
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.MetricsPruner

  require Ash.Query

  @now ~U[2026-11-07 12:00:00Z]

  defp metric!(server, type, value, at, labels \\ %{"source" => "fusebox_heartbeat"}) do
    Metric.create!(
      %{
        server_id: server.id,
        metric_type: type,
        value: value,
        unit: "%",
        recorded_at: at,
        labels: labels
      },
      authorize?: false
    )
  end

  defp rows(server, type) do
    Metric
    |> Ash.Query.filter(server_id == ^server.id and metric_type == ^type)
    |> Ash.Query.sort(recorded_at: :asc)
    |> Ash.read!(authorize?: false)
  end

  test "old raw rows fold into hourly averages per series; the last 7 days stay raw" do
    server = Factory.create!(:server)

    # 10 days back: three samples in 09:00, one in 10:00
    metric!(server, :cpu, 10.0, ~U[2026-10-28 09:01:00Z])
    metric!(server, :cpu, 20.0, ~U[2026-10-28 09:30:00Z])
    metric!(server, :cpu, 60.0, ~U[2026-10-28 09:59:00Z])
    metric!(server, :cpu, 5.0, ~U[2026-10-28 10:15:00Z])
    # a load series with a different label is its own series
    metric!(server, :load, 2.0, ~U[2026-10-28 09:10:00Z], %{
      "source" => "fusebox_heartbeat",
      "window" => "1"
    })

    metric!(server, :load, 4.0, ~U[2026-10-28 09:20:00Z], %{
      "source" => "fusebox_heartbeat",
      "window" => "5"
    })

    # 3 days back: stays raw
    metric!(server, :cpu, 50.0, ~U[2026-11-04 09:00:00Z])
    metric!(server, :cpu, 70.0, ~U[2026-11-04 09:10:00Z])

    assert {6, 4} = MetricsPruner.downsample(@now)

    assert [nine, ten, raw1, raw2] = rows(server, :cpu)
    assert nine.recorded_at == ~U[2026-10-28 09:00:00Z]
    assert_in_delta nine.value, 30.0, 0.001
    assert nine.labels["rollup"] == "hour"
    assert nine.labels["samples"] == 3
    assert nine.labels["max"] == 60.0
    assert nine.labels["source"] == "fusebox_heartbeat"
    assert ten.recorded_at == ~U[2026-10-28 10:00:00Z]
    assert {raw1.value, raw2.value} == {50.0, 70.0}
    refute Map.has_key?(raw1.labels, "rollup")

    assert server |> rows(:load) |> Enum.map(& &1.labels["window"]) |> Enum.sort() == ["1", "5"]

    # Rollups are not rolled up again.
    assert {0, 0} = MetricsPruner.downsample(@now)
    assert length(rows(server, :cpu)) == 4
  end

  test "the 7-day line splits a day: only the part older than 7 days folds" do
    server = Factory.create!(:server)
    metric!(server, :cpu, 10.0, ~U[2026-10-31 11:00:00Z])
    metric!(server, :cpu, 30.0, ~U[2026-10-31 11:30:00Z])
    metric!(server, :cpu, 99.0, ~U[2026-10-31 12:30:00Z])

    assert {2, 1} = MetricsPruner.downsample(@now)
    assert [%{labels: %{"rollup" => "hour"}}, %{value: 99.0} = raw] = rows(server, :cpu)
    refute Map.has_key?(raw.labels, "rollup")
  end

  test "recent_query reads only the last 15 minutes" do
    server = Factory.create!(:server)
    now = DateTime.truncate(DateTime.utc_now(), :second)
    metric!(server, :cpu, 1.0, DateTime.shift(now, hour: -1))
    metric!(server, :cpu, 2.0, DateTime.shift(now, minute: -1))

    rows =
      MetricHelpers.recent_query()
      |> Ash.Query.filter(server_id == ^server.id)
      |> Ash.read!(authorize?: false)

    assert Enum.map(rows, & &1.value) == [2.0]
    assert MetricHelpers.latest_for_server(server.id).cpu == 2.0
  end
end
