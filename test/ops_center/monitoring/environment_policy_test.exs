defmodule OpsCenter.Monitoring.EnvironmentPolicyTest do
  @moduledoc """
  B-64: alert policy per environment. A test project's alerts never page
  (they still notify), and thresholds can differ per environment through
  config. Live, unset and unattributed alerts are routed exactly as before.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Factory
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.EnvironmentPolicy
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.VmOomKilled

  require Ash.Query

  describe "cap_route/2" do
    test "test turns :page into :notify and leaves the rest" do
      assert EnvironmentPolicy.cap_route(:page, :test) == :notify
      assert EnvironmentPolicy.cap_route(:notify, :test) == :notify
      assert EnvironmentPolicy.cap_route(:dashboard, :test) == :dashboard
    end

    test "live and unset are unchanged" do
      for env <- [:live, nil], route <- [:page, :notify, :dashboard] do
        assert EnvironmentPolicy.cap_route(route, env) == route
      end
    end
  end

  describe "max_route/1" do
    test ":notify only when every environment is test" do
      assert EnvironmentPolicy.max_route([:test]) == :notify
      assert EnvironmentPolicy.max_route([:test, :test]) == :notify
      assert EnvironmentPolicy.max_route([:test, :live]) == :page
      assert EnvironmentPolicy.max_route([:test, nil]) == :page
      assert EnvironmentPolicy.max_route([]) == :page
    end
  end

  describe "threshold/3" do
    setup do
      on_exit(fn -> Application.delete_env(:ops_center, EnvironmentPolicy) end)
    end

    test "returns the default when nothing is configured" do
      assert EnvironmentPolicy.threshold(:error_rate_min_count, :test, 10) == 10
      assert EnvironmentPolicy.threshold(:error_rate_min_count, nil, 10) == 10
    end

    test "a configured environment threshold wins for that environment only" do
      Application.put_env(:ops_center, EnvironmentPolicy, thresholds: %{test: %{error_rate_min_count: 50}})

      assert EnvironmentPolicy.threshold(:error_rate_min_count, :test, 10) == 50
      assert EnvironmentPolicy.threshold(:error_rate_min_count, :live, 10) == 10
      assert EnvironmentPolicy.threshold(:error_rate_min_count, nil, 10) == 10
      assert EnvironmentPolicy.threshold(:other_key, :test, 3) == 3
    end

    test "threshold_for_slug/3 looks the project's environment up" do
      Application.put_env(:ops_center, EnvironmentPolicy, thresholds: %{test: %{log_silence_min_daily_lines: 500}})

      t = Factory.create!(:project, %{environment: :test})
      l = Factory.create!(:project, %{environment: :live})

      assert EnvironmentPolicy.threshold_for_slug(:log_silence_min_daily_lines, t.slug, 100) ==
               500

      assert EnvironmentPolicy.threshold_for_slug(:log_silence_min_daily_lines, l.slug, 100) ==
               100

      assert EnvironmentPolicy.threshold_for_slug(:log_silence_min_daily_lines, "unknown", 100) ==
               100
    end
  end

  test "environments_for_slugs/1 maps slugs with an environment" do
    t = Factory.create!(:project, %{environment: :test})
    u = Factory.create!(:project)

    assert EnvironmentPolicy.environments_for_slugs([t.slug, u.slug, "nope"]) == %{
             t.slug => :test
           }

    assert EnvironmentPolicy.environments_for_slugs([]) == %{}
  end

  describe "dispatch caps a test project's paging alert" do
    defp alert_for(service_name) do
      Alert
      |> Ash.Query.filter(service_name == ^service_name)
      |> Ash.read_one!(authorize?: false)
    end

    defp dispatch!(project) do
      scope = "#{project.slug}/oom-#{System.unique_integer([:positive])}"

      :ok =
        Monitoring.dispatch_findings([
          %Finding{
            rule_module: VmOomKilled,
            scope_key: scope,
            severity: :critical,
            message: "oom",
            project: project.slug
          }
        ])

      alert_for(scope)
    end

    test "a test project's :page alert is stored as notify, with the reason" do
      alert = dispatch!(Factory.create!(:project, %{environment: :test}))

      assert alert.metadata["tier"] == "notify"
      assert alert.metadata["environment"] == "test"
      assert alert.metadata["tier_capped_from"] == "page"
      # Severity stays what the rule said; only the routing is capped.
      assert alert.severity == :critical
      assert OpsCenter.Agent.DiscordNotifier.alert_tier(alert) == :notify
    end

    test "live and unset projects page as before, with no new metadata" do
      for attrs <- [%{environment: :live}, %{}] do
        alert = dispatch!(Factory.create!(:project, attrs))

        assert alert.metadata["tier"] == "page"
        refute Map.has_key?(alert.metadata, "tier_capped_from")
        refute Map.has_key?(alert.metadata, "environment")
      end
    end
  end
end
