defmodule OpsCenter.Insight.MetricAnomalyDbTest do
  @moduledoc """
  B-2742 regression: `series/1` passes metric types into raw SQL `ANY($1)` —
  the column is text-backed, so the params must be BINARIES. With atoms the
  scan failed on every run in prod ("Postgrex expected a binary, got :disk")
  and the metric-anomaly pipeline never emitted a single signal.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Metric
  alias OpsCenter.Domain.Server
  alias OpsCenter.Insight.MetricAnomaly

  test "series/1 reads host metric series without the atom/binary encode error" do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    server =
      Server.create!(
        %{
          name: "serverX",
          hostname: "serverX",
          ip_address: "10.80.99.1",
          wireguard_ip: "10.80.99.1",
          status: :online
        },
        authorize?: false
      )

    for i <- 1..80 do
      Metric.create!(
        %{
          server_id: server.id,
          metric_type: :disk,
          value: 60.0 + rem(i, 3),
          unit: "%",
          recorded_at: DateTime.shift(now, minute: -i),
          labels: %{"source" => "fusebox_heartbeat"}
        },
        authorize?: false
      )
    end

    series = MetricAnomaly.series(now)

    key =
      Enum.find(Map.keys(series), fn {id, name, type, _w} ->
        id == server.id and name == "serverX" and type == :disk
      end)

    assert key, "expected the serverX disk series, got: #{inspect(Map.keys(series))}"
    assert length(series[key]) == 80
  end
end
