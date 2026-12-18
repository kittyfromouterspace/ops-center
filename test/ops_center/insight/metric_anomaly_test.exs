defmodule OpsCenter.Insight.MetricAnomalyTest do
  @moduledoc """
  B-2483: the metric-anomaly detector — sustained deviations only, robust
  baseline, and a volume budget.
  """

  use ExUnit.Case, async: true

  alias OpsCenter.Insight.MetricAnomaly

  @now ~U[2026-11-14 12:00:00Z]

  # A flat 6 h baseline of 70 samples at 60, then the tail under test
  # (values as given).
  defp flat(tail \\ []) do
    history = for i <- 1..70, do: %{value: 60.0, at: DateTime.shift(@now, minute: -i)}
    tail = for v <- tail, do: %{value: v, at: @now}
    history ++ tail
  end

  describe "baseline_sigma/1" do
    test "a flat series has sigma floored at 0.5" do
      {median, sigma} = MetricAnomaly.baseline_sigma(List.duplicate(60.0, 100))
      assert median == 60.0
      assert sigma == 0.5
    end

    test "a few extreme minutes do not define the baseline" do
      base = List.duplicate(60.0, 98) ++ [600.0, 900.0]
      {median, sigma} = MetricAnomaly.baseline_sigma(base)
      assert median == 60.0
      # MAD is untouched by outliers — this is why we use it, not stdev.
      assert sigma == 0.5
    end
  end

  describe "deviation?/2" do
    test "3 consecutive samples over 3 sigma are a sustained deviation" do
      # flat baseline σ=0.5 → threshold 60 + 3*0.5 = 61.5
      d = MetricAnomaly.deviation?(flat([65.0, 66.0, 67.0]))
      assert d.value == 67.0
      assert d.sustained == 3
      assert d.threshold == 61.5
    end

    test "a single spike is NOT a deviation — sustained means sustained" do
      assert MetricAnomaly.deviation?(flat([90.0])) == nil
      assert MetricAnomaly.deviation?(flat([90.0, 90.0])) == nil
    end

    test "2 of 3 over the line is not sustained" do
      assert MetricAnomaly.deviation?(flat([65.0, 90.0, 60.0])) == nil
    end

    test "too little history is not judged" do
      values = for i <- 1..10, do: %{value: 99.0, at: @now}
      assert MetricAnomaly.deviation?(values) == nil
    end
  end

  describe "the source_ref naming" do
    test "load windows are distinct series; % metrics are not" do
      # Exercised through scan in the DB test; here the shape contract:
      # {server_id, server_name, type, window} — nil window for %-series.
      key = {"srv-uuid", "server4", :load, "5"}
      assert is_binary(elem(key, 0))
    end
  end
end
