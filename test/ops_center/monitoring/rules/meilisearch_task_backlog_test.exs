defmodule OpsCenter.Monitoring.Rules.MeilisearchTaskBacklogTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.MeilisearchTaskBacklog, as: Rule

  describe "finding/2" do
    test "quiet at and below the warning threshold" do
      assert Rule.finding("server1", {:ok, 0}) == []
      assert Rule.finding("server1", {:ok, 200}) == []
    end

    test "warning above 200 enqueued tasks" do
      assert [%{severity: :warning, scope_key: "server1"} = finding] =
               Rule.finding("server1", {:ok, 201})

      assert finding.message =~ "201"
    end

    test "critical above 1000 enqueued tasks" do
      assert [%{severity: :critical, scope_key: "server2"}] =
               Rule.finding("server2", {:ok, 1_001})
    end

    test "unknown probe result stays quiet" do
      assert Rule.finding("server1", :unknown) == []
    end
  end

  test "rule metadata" do
    assert Rule.route() == :notify
    assert Rule.shadow_until() == ~U[2026-06-15 00:00:00Z]
    assert Rule.runbook_path() == "meilisearch.md"
    assert Rule.remediation_hint() =~ "Pause example_app"
  end
end
