defmodule OpsCenter.Monitoring.Rules.HaproxyBackendStaleTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.HaproxyBackendStale

  @now ~U[2026-06-04 12:00:00Z]

  defp probe(status, age_s), do: %{status_code: status, probed_at: DateTime.shift(@now, second: -age_s)}

  defp check(overrides) do
    Map.merge(
      %{
        slug: "cafemanager",
        domain: "api.cafemanager.ai",
        healthy?: true,
        statuses: [probe(503, 10), probe(503, 70)]
      },
      Map.new(overrides)
    )
  end

  describe "findings/2" do
    test "fires when the app is healthy but the edge shows a sustained gateway 5xx" do
      assert [%Finding{} = f] = HaproxyBackendStale.findings([check([])], @now)
      assert f.scope_key == "api.cafemanager.ai"
      assert f.severity == :warning
      assert f.metadata["status_code"] == 503
      assert f.metadata["slug"] == "cafemanager"
    end

    test "does not fire when the replica is not healthy (that's HAProxyDown's job)" do
      assert [] = HaproxyBackendStale.findings([check(healthy?: false)], @now)
    end

    test "does not fire on a single 5xx blip (only the latest is 5xx)" do
      assert [] =
               HaproxyBackendStale.findings(
                 [check(statuses: [probe(503, 10), probe(200, 70)])],
                 @now
               )
    end

    test "does not fire when the latest probe is stale" do
      stale = check(statuses: [probe(503, 600), probe(503, 660)])
      assert [] = HaproxyBackendStale.findings([stale], @now)
    end

    test "does not fire when the edge is healthy (2xx)" do
      assert [] =
               HaproxyBackendStale.findings(
                 [check(statuses: [probe(200, 10), probe(200, 70)])],
                 @now
               )
    end

    test "does not fire on a 500 (app error, not a gateway/backend 5xx)" do
      assert [] =
               HaproxyBackendStale.findings(
                 [check(statuses: [probe(500, 10), probe(500, 70)])],
                 @now
               )
    end

    test "fires for 502 and 504 too" do
      assert [_] =
               HaproxyBackendStale.findings(
                 [check(statuses: [probe(502, 10), probe(504, 70)])],
                 @now
               )
    end
  end
end
