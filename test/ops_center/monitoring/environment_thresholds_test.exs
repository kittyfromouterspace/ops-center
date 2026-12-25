defmodule OpsCenter.Monitoring.EnvironmentThresholdsTest do
  @moduledoc """
  B-64: the log-based rules take their thresholds per project through
  `EnvironmentPolicy`; the default (nothing configured) is the old constant.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Factory
  alias OpsCenter.LogAnalysis.Rules.ErrorRateSpike
  alias OpsCenter.Monitoring.EnvironmentPolicy
  alias OpsCenter.Monitoring.Rules.LogShippingSilent

  setup do
    on_exit(fn -> Application.delete_env(:ops_center, EnvironmentPolicy) end)
  end

  defp errors(service, n) do
    t = DateTime.utc_now() |> DateTime.shift(second: -30) |> DateTime.to_iso8601()
    for i <- 1..n, do: %{"_time" => t, "service" => service, "_msg" => "boom #{i}", "host" => "h"}
  end

  test "error_rate_spike: a configured test minimum keeps a test project quiet; live still fires" do
    t = Factory.create!(:project, %{environment: :test})
    l = Factory.create!(:project, %{environment: :live})

    entries = errors(t.slug, 20) ++ errors(l.slug, 20)

    assert entries |> ErrorRateSpike.detect() |> Enum.map(& &1.scope_key) |> Enum.sort() ==
             Enum.sort([t.slug, l.slug])

    Application.put_env(:ops_center, EnvironmentPolicy, thresholds: %{test: %{error_rate_min_count: 50}})

    assert entries |> ErrorRateSpike.detect() |> Enum.map(& &1.scope_key) == [l.slug]
  end

  test "error_rate_spike: a configured test multiplier applies to test only" do
    t = Factory.create!(:project, %{environment: :test})

    Application.put_env(:ops_center, EnvironmentPolicy, thresholds: %{test: %{error_rate_spike_multiplier: 1_000.0}})

    assert ErrorRateSpike.detect(errors(t.slug, 20)) == []
  end

  test "log_shipping_silent: a configured test daily floor applies to test projects only" do
    t = Factory.create!(:project, %{environment: :test})
    l = Factory.create!(:project, %{environment: :live})
    day = [%{"service" => t.slug, "lines" => "300"}, %{"service" => l.slug, "lines" => "300"}]
    live = MapSet.new([t.slug, l.slug])

    assert "server5"
           |> LogShippingSilent.silent_sources(day, [], live)
           |> Enum.map(&elem(&1, 1))
           |> Enum.sort() ==
             Enum.sort([t.slug, l.slug])

    Application.put_env(:ops_center, EnvironmentPolicy, thresholds: %{test: %{log_silence_min_daily_lines: 1_000}})

    assert LogShippingSilent.silent_sources("server5", day, [], live) == [{:app, l.slug, 300}]
  end
end
