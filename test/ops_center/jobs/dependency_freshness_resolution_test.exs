defmodule OpsCenter.Jobs.DependencyFreshnessResolutionTest do
  @moduledoc """
  B-1430 — a dependency advisory that has actually been FIXED must stop alerting.

  Nothing could close these alerts before. DepVulnerable/DepOutdated are
  `job_fired?`, so MonitoringTick excludes them from absence-resolution
  (B-1071) and ProjectMonitor is excluded too (B-1415); and
  `AlertManager.submit_findings/1` reaches the UPSERT-ONLY
  `Monitoring.dispatch_findings/1`. So the board could only ever grow.

  Observed 2026-09-08: B-1429 removed cowboy from blog, blog rebuilt and
  redeployed, and `blog/cowlib@2.19.0` stayed active with
  `consecutive_failures: 1` — not re-found, and not closable. In the same run
  `other_app/nanoid@2.1.0` went 1 -> 2 because it genuinely still
  existed. The sweep could tell them apart perfectly; it just had no way to act
  on the first.

  These tests cover the decisions NOT to resolve, which is where the danger is.
  A resolution bug here recreates the false-clean board that B-1415 and B-1426
  were written to fix, and a passing happy-path test would never notice.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.DependencyFreshnessCheck
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.DepOutdated
  alias OpsCenter.Monitoring.Rules.DepVulnerable

  defp alert(type, service_name), do: %{alert_type: type, service_name: service_name}

  defp vuln_finding(scope_key) do
    %Finding{
      rule_module: DepVulnerable,
      scope_key: scope_key,
      severity: :warning,
      message: "test"
    }
  end

  defp swept(slugs), do: MapSet.new(slugs)

  test "an advisory that is gone from the lockfile is resolved" do
    # The blog/cowlib case: swept this run, no longer found.
    active = [alert(:dep_vulnerable, "blog/cowlib@2.19.0")]

    assert [%{service_name: "blog/cowlib@2.19.0"}] =
             DependencyFreshnessCheck.stale_alerts(active, swept(["blog"]), [])
  end

  test "an advisory still present is left alone" do
    # The other_app/nanoid case: swept, and still found.
    active = [alert(:dep_vulnerable, "other_app/nanoid@2.1.0")]
    findings = [vuln_finding("other_app/nanoid@2.1.0")]

    assert [] =
             DependencyFreshnessCheck.stale_alerts(active, swept(["other_app"]), findings)
  end

  describe "fence 2 — only projects actually swept" do
    test "a project with no snapshot has its alerts HELD, not resolved" do
      # No snapshot means the run produced no findings for it. That is
      # "unknown", not "fixed" — resolving here is how a scanner goes quiet
      # about a project it simply stopped looking at.
      active = [alert(:dep_vulnerable, "example_app/ash@3.27.7")]

      assert [] = DependencyFreshnessCheck.stale_alerts(active, swept(["blog"]), [])
    end
  end

  describe "fence 3 — only scope keys this job owns" do
    test "DepPackageChecker's bare package@version keys are never touched" do
      # DepPackageChecker fires DepVulnerable too, keyed `package@version` with
      # NO project prefix, and this job never emits that shape. Resolving
      # rule-wide would wipe every checker alert on every single run.
      active = [
        alert(:dep_vulnerable, "hpax@1.0.3"),
        alert(:dep_vulnerable, "req@0.5.17")
      ]

      assert [] = DependencyFreshnessCheck.stale_alerts(active, swept(["blog"]), [])
    end

    test "a project-prefixed key whose slug was not swept is also untouched" do
      active = [alert(:dep_vulnerable, "some_other_app/cowlib@2.19.0")]

      assert [] = DependencyFreshnessCheck.stale_alerts(active, swept(["blog"]), [])
    end

    test "unrelated alert types are never resolved by this job" do
      active = [
        alert(:app_heartbeat_stale, "blog"),
        alert(:meilisearch_task_backlog, "server7")
      ]

      assert [] = DependencyFreshnessCheck.stale_alerts(active, swept(["blog", "server7"]), [])
    end
  end

  describe "DepOutdated is keyed on the bare slug" do
    test "resolved when the project is swept and reports nothing" do
      active = [alert(:dep_outdated, "blog")]

      assert [%{service_name: "blog"}] =
               DependencyFreshnessCheck.stale_alerts(active, swept(["blog"]), [])
    end

    test "held when the project was not swept" do
      active = [alert(:dep_outdated, "blog")]

      assert [] = DependencyFreshnessCheck.stale_alerts(active, swept(["example_app"]), [])
    end
  end

  describe "DepOutdated per package (B-2318: slug/pkg)" do
    defp outdated_finding(scope_key) do
      %Finding{
        rule_module: DepOutdated,
        scope_key: scope_key,
        severity: :info,
        message: "outdated"
      }
    end

    test "a bumped package resolves on its own while its neighbour stays" do
      active = [alert(:dep_outdated, "blog/phoenix"), alert(:dep_outdated, "blog/ecto")]

      assert [%{service_name: "blog/phoenix"}] =
               DependencyFreshnessCheck.stale_alerts(active, swept(["blog"]), [
                 outdated_finding("blog/ecto")
               ])
    end

    test "the legacy per-project row is resolved once the split findings replace it" do
      active = [alert(:dep_outdated, "blog"), alert(:dep_outdated, "blog/ecto")]

      assert [%{service_name: "blog"}] =
               DependencyFreshnessCheck.stale_alerts(active, swept(["blog"]), [
                 outdated_finding("blog/ecto")
               ])
    end

    test "held when the project was not swept" do
      assert [] =
               DependencyFreshnessCheck.stale_alerts(
                 [alert(:dep_outdated, "blog/ecto")],
                 swept(["example_app"]),
                 []
               )
    end
  end

  test "a mixed run resolves only the fixed ones" do
    active = [
      alert(:dep_vulnerable, "blog/cowlib@2.19.0"),
      alert(:dep_vulnerable, "blog/tar@7.4.3"),
      alert(:dep_vulnerable, "other_app/quill@2.0.3"),
      alert(:dep_vulnerable, "hpax@1.0.3"),
      alert(:dep_vulnerable, "coding_agent/decimal@2.4.1")
    ]

    findings = [vuln_finding("other_app/quill@2.0.3")]

    resolved =
      active
      |> DependencyFreshnessCheck.stale_alerts(swept(["blog", "other_app"]), findings)
      |> Enum.map(& &1.service_name)
      |> Enum.sort()

    # quill still fires; hpax is the checker's bare key; coding_agent was not
    # swept. Only blog's two genuinely-fixed advisories close.
    assert resolved == ["blog/cowlib@2.19.0", "blog/tar@7.4.3"]
  end

  test "an empty active list is a no-op" do
    assert [] = DependencyFreshnessCheck.stale_alerts([], swept(["blog"]), [])
  end
end
