defmodule OpsCenter.Jobs.FindingJanitorTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.FindingJanitor

  @now ~U[2026-10-01 12:00:00Z]
  @id "3754b686-f5cf-4a5b-b2a3-2fc3e63c03f5"

  defp alert(status, hours_ago) do
    %{
      status: status,
      resolved_at: hours_ago && DateTime.shift(@now, hour: -hours_ago),
      alert_type: "replica_down",
      service_name: "coding_agent"
    }
  end

  defp facts(alerts \\ %{}, deps \\ %{}), do: %{alerts: alerts, deps: deps}

  describe "alert-sourced findings" do
    test "closed once the alert has stayed resolved for 24h, with the evidence" do
      assert {:close, summary} =
               FindingJanitor.verdict(
                 "ops-agent:alert:" <> @id,
                 facts(%{@id => alert(:resolved, 25)}),
                 @now
               )

      assert summary =~ @id
      assert summary =~ "replica_down on coding_agent"
    end

    test "kept while recently resolved, active or acknowledged (still true)" do
      for a <- [alert(:resolved, 3), alert(:active, nil), alert(:acknowledged, nil)] do
        assert :keep ==
                 FindingJanitor.verdict("ops-agent:alert:" <> @id, facts(%{@id => a}), @now)
      end
    end

    test "a prefixed trigger id (alert/<uuid>, alert-<uuid>) still finds its alert" do
      f = facts(%{@id => alert(:resolved, 25)})

      for raw <- ["alert/" <> @id, "alert-" <> @id] do
        assert {:close, _} = FindingJanitor.verdict("ops-agent:alert:" <> raw, f, @now)
      end
    end

    test "kept when the alert is unknown (no evidence, no close)" do
      assert :keep == FindingJanitor.verdict("ops-agent:alert:" <> @id, facts(), @now)
      assert :keep == FindingJanitor.verdict("ops-agent:alert:host-updates/x", facts(), @now)
    end
  end

  describe "dependency findings" do
    test "closed when the project has had no active dep alert for 24h" do
      deps = %{"blog" => %{active?: false, last_resolved_at: DateTime.shift(@now, hour: -30)}}

      for source <- ~w(ops-agent:deps:dep-handoff-failed/blog
                       ops-agent:deps:dep-fix-result/blog/a6dac7129d14) do
        assert {:close, s} = FindingJanitor.verdict(source, facts(%{}, deps), @now)
        assert s =~ "blog has had no active dep_vulnerable alert"
      end
    end

    test "kept while the project still has an active advisory or cleared only recently" do
      active = %{"build_agent" => %{active?: true, last_resolved_at: nil}}

      recent = %{
        "build_agent" => %{active?: false, last_resolved_at: DateTime.shift(@now, hour: -1)}
      }

      for deps <- [active, recent] do
        assert :keep ==
                 FindingJanitor.verdict(
                   "ops-agent:deps:dep-no-fix/build_agent",
                   facts(%{}, deps),
                   @now
                 )
      end
    end

    test "a project with no dep alert history at all is clear" do
      assert {:close, _} =
               FindingJanitor.verdict("ops-agent:deps:dep-handoff-stalled/fusebox", facts(), @now)
    end
  end

  test "sources with no machine-checkable condition are left alone" do
    for source <- [nil, "ops-agent:log_finding:x", "ops-agent:metric:y", "Split from B-1546"] do
      assert :keep == FindingJanitor.verdict(source, facts(), @now)
    end
  end

  describe "B-2561: log_finding close and the 14-day age-out (decide/3)" do
    @lf "9f3c1b2a-1111-4222-8333-444455556666"

    defp item(source, touched_days_ago),
      do: %{
        id: "item-#{System.unique_integer([:positive])}",
        source: source,
        updated_at: DateTime.shift(@now, day: -touched_days_ago)
      }

    defp lf(status, hours_ago),
      do: %{
        status: status,
        resolved_at: hours_ago && DateTime.shift(@now, hour: -hours_ago),
        rule_name: :connection_failure,
        scope_key: "example_app"
      }

    defp f(extra), do: Map.merge(facts(), Map.put_new(extra, :mode, :authoritative))

    test "a log finding resolved 24h+ closes; open or recently resolved is kept, however old the ticket" do
      assert {:close, why} =
               FindingJanitor.decide(
                 item("ops-agent:log_finding:#{@lf}", 1),
                 f(%{log_findings: %{@lf => lf(:resolved, 30)}}),
                 @now
               )

      assert why =~ "log finding #{@lf}"

      for live <- [lf(:new, nil), lf(:acknowledged, nil), lf(:muted, nil), lf(:resolved, 2)] do
        assert :keep ==
                 FindingJanitor.decide(
                   item("ops-agent:log_finding:#{@lf}", 60),
                   f(%{log_findings: %{@lf => live}}),
                   @now
                 )
      end
    end

    test "an uncheckable finding ages out after 14 untouched days; a touch resets the clock" do
      for source <- [
            "ops-agent:log_finding:duckdb-spill",
            "ops-agent:metric:disk",
            "ops-agent:alert:sre/blindspot-dns",
            "ops-agent:alert:#{@id}"
          ] do
        assert {:close, why} = FindingJanitor.decide(item(source, 15), f(%{}), @now), source
        assert why =~ "Aged out"
        assert :keep == FindingJanitor.decide(item(source, 13), f(%{}), @now), source
      end

      old = item("ops-agent:metric:disk", 30)

      assert :keep ==
               FindingJanitor.decide(
                 old,
                 f(%{touched: %{old.id => DateTime.shift(@now, day: -2)}}),
                 @now
               )
    end

    test "never aged out: a live alert, a deps finding, a manual one" do
      assert :keep ==
               FindingJanitor.decide(
                 item("ops-agent:alert:#{@id}", 60),
                 f(%{alerts: %{@id => alert(:active, nil)}}),
                 @now
               )

      assert :keep ==
               FindingJanitor.decide(
                 item("ops-agent:deps:dep-no-fix/blog", 60),
                 f(%{deps: %{"blog" => %{active?: true, last_resolved_at: nil}}}),
                 @now
               )

      assert :keep == FindingJanitor.decide(item("ops-agent:manual:note", 60), f(%{}), @now)
    end

    test "shadow (the default) reports the close and keeps the ticket; the alert close is not gated" do
      # B-2561 flip: prod config now sets :authoritative — pin the mode the
      # behaviour under test needs instead of relying on the default.
      configured = Application.fetch_env!(:ops_center, :finding_janitor_mode)
      Application.put_env(:ops_center, :finding_janitor_mode, :shadow)
      on_exit(fn -> Application.put_env(:ops_center, :finding_janitor_mode, configured) end)

      assert {:would_close, _} =
               FindingJanitor.decide(item("ops-agent:metric:disk", 30), f(%{mode: :shadow}), @now)

      assert {:close, _} =
               FindingJanitor.decide(
                 item("ops-agent:alert:#{@id}", 1),
                 f(%{mode: :shadow, alerts: %{@id => alert(:resolved, 30)}}),
                 @now
               )

      assert FindingJanitor.mode() == :shadow
    end
  end
end
