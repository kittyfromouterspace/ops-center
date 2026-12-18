defmodule OpsCenter.Monitoring.Rules.DepRuleRoutingTest do
  @moduledoc """
  B-1071 — the dependency rules must never page.

  Both `DepVulnerable` and `DepOutdated` are marker modules: their findings are
  submitted by jobs (`DepPackageChecker`, `DependencyFreshnessCheck`), not by
  their own `evaluate/0`. Neither overrode `route/0`, so both silently inherited
  the behaviour default of `:page` — while their own moduledocs claimed
  "notify; page if critical" and "Info tier only ... no page" respectively.

  Nothing had noticed because the whole pipeline was dark: dependency capture is
  gated on `BUILD_AGENT_DEPS_AUDIT`, which was never set, so no snapshot ever
  existed and no finding was ever submitted. The first build after enabling it
  would have been the first time anyone learned the tier was wrong.

  The remedy for a dependency advisory is a scheduled build. That is never a
  reason to wake someone at 3am.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.DepOutdated
  alias OpsCenter.Monitoring.Rules.DepVulnerable

  describe "neither dependency rule may page" do
    test "DepVulnerable routes to :notify" do
      assert DepVulnerable.route() == :notify
    end

    test "DepOutdated routes to :notify" do
      assert DepOutdated.route() == :notify
    end

    test "the route is EXPLICIT, not inherited" do
      # The behaviour default is `:page`. If someone deletes the override, the
      # rules go back to paging silently — which is exactly how they got here.
      # Asserting the source carries the override makes that a failing test
      # rather than a 3am surprise.
      for mod <- [DepVulnerable, DepOutdated] do
        src = mod.module_info(:compile)[:source] |> to_string() |> File.read!()

        assert src =~ "def route, do: :notify",
               "#{inspect(mod)} must declare its route explicitly, not inherit :page"
      end
    end
  end

  describe "marker-module contract" do
    test "neither produces findings on its own evaluation tick" do
      # They are fired by jobs. Evaluating on every monitoring cycle would
      # re-alert continuously for a condition that only changes on a build.
      assert DepVulnerable.evaluate() == []
      assert DepOutdated.evaluate() == []
    end

    test "both name a runbook that exists on disk" do
      # The registry enforces this at boot; asserting it here fails in CI
      # instead of refusing to start the app.
      for mod <- [DepVulnerable, DepOutdated] do
        path = Path.join("infrastructure/runbooks", mod.runbook_path())
        assert File.exists?(path), "missing runbook #{path} for #{inspect(mod)}"
      end
    end
  end
end
