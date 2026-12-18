defmodule OpsCenter.Domain.MetricTimeRangeTest do
  @moduledoc """
  B-2479: `query_metrics` (`Metric.time_range`) declared a `metric_type`
  argument and never filtered on it, so asking for `cpu` returned every type.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Metric

  setup do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    for {type, value} <- [cpu: 10.0, memory: 20.0, disk: 30.0] do
      Metric.create!(%{metric_type: type, value: value, recorded_at: now}, authorize?: false)
    end

    %{from: DateTime.shift(now, minute: -1), to: DateTime.shift(now, minute: 1)}
  end

  defp types(rows), do: rows |> Enum.map(& &1.metric_type) |> Enum.sort()

  test "metric_type narrows the result to that type", %{from: from, to: to} do
    rows =
      Metric
      |> Ash.Query.for_read(:time_range, %{start_time: from, end_time: to, metric_type: :cpu})
      |> Ash.read!(authorize?: false)

    assert types(rows) == [:cpu]
  end

  test "without metric_type every type in the window comes back", %{from: from, to: to} do
    assert from |> Metric.time_range!(to, authorize?: false) |> types() == [:cpu, :disk, :memory]
  end
end
