defmodule OpsCenter.Insight.MetricAnomalyScoreTest do
  @moduledoc """
  B-3228 — a sustained metric anomaly is real evidence and belongs to its host.

  A swap spike on server7 (100% vs 62±7.5) used to score anomaly_magnitude 0
  because the scorer only read log-spike ratios, and the situation listed no
  projects although the host runs several.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Scorer

  test "a 5-sigma anomaly contributes magnitude instead of 0" do
    member = %{metadata: %{"value" => 100.0, "median" => 62.4, "sigma" => 7.56}}

    magnitude = Scorer.anomaly_magnitude([member])

    assert magnitude > 0.8 and magnitude <= 1.0
  end

  test "a log-spike ratio still works" do
    assert Scorer.anomaly_magnitude([%{metadata: %{"ratio" => "10x"}}]) == 0.5
  end

  test "the observation inherits the projects running on its server" do
    graph =
      EntityGraph.build(%{
        replicas: [{"coding_agent", "server7"}, {"build_agent", "server7"}]
      })

    signal = %{
      source_ref: "metric:swap:server7",
      facts: %{"metric_type" => "swap", "window" => "30m"},
      entities: ["server:server7"],
      observed_at: ~U[2026-11-29 10:00:00Z]
    }

    observation = Correlator.metric_anomaly_observation(signal, graph)

    assert observation.projects == ["build_agent", "coding_agent"]
    assert observation.owner_projects == observation.projects
  end
end
