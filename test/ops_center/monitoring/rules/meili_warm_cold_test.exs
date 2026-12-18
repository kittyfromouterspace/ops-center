defmodule OpsCenter.Monitoring.Rules.MeiliWarmColdTest do
  @moduledoc "B-2213: a Meili host that rejoins the pool cold is no longer silent."
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.MeiliWarmCold

  @max 15 * 60_000

  test "a return forced by the cap while the prewarm still runs is reported" do
    warm = %{state: :running, status: %{"state" => "running", "started_at" => 1}}
    f = MeiliWarmCold.finding("server4", warm, @max)

    assert f.scope_key == "server4"
    assert f.severity == :warning
    assert f.message =~ "after 15 min"
    assert f.metadata["outcome"] == "capped"
  end

  test "a return after a failed prewarm is reported" do
    f = MeiliWarmCold.finding("server5", %{state: :failed, status: %{"state" => "failed"}}, @max)
    assert f.metadata["outcome"] == "failed"
  end

  test "a finished prewarm, or a host with none, is silent" do
    assert MeiliWarmCold.finding("server5", %{state: :done, status: %{"state" => "done"}}, @max) ==
             nil

    assert MeiliWarmCold.finding("server5", %{state: :absent, status: %{}}, @max) == nil
    assert MeiliWarmCold.finding("server5", :error, @max) == nil
  end

  test "it is an event alert: notify tier, ages out, never resolved by absence" do
    assert MeiliWarmCold.route() == :notify
    assert MeiliWarmCold.event_ttl_ms() == to_timeout(hour: 6)
    refute MeiliWarmCold in OpsCenter.Monitoring.Registry.rules()
  end
end
