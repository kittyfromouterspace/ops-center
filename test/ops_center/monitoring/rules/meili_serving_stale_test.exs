defmodule OpsCenter.Monitoring.Rules.MeiliServingStaleTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.MeiliServingStale, as: Rule

  @now ~U[2026-07-03 12:00:00Z]

  defp hwm_hours_ago(h), do: Integer.to_string(DateTime.to_unix(@now, :millisecond) - round(h * 3_600_000))

  defp row(attrs) do
    Map.merge(
      %{
        server_name: "server4",
        meili_role: :serving,
        doc_count: 41_000_000,
        is_indexing: false,
        adopted_hwm: hwm_hours_ago(1),
        received_hwm: hwm_hours_ago(1)
      },
      Map.new(attrs)
    )
  end

  defp build_row(attrs \\ []) do
    row(
      Keyword.merge(
        [server_name: "server6", meili_role: :build, doc_count: 42_000_000, adopted_hwm: nil],
        attrs
      )
    )
  end

  describe "findings_for/2 (pure decision core)" do
    test "quiet when every serving host's adopted snapshot is within budget" do
      rows = [build_row(), row(adopted_hwm: hwm_hours_ago(1)), row(server_name: "server5")]
      assert Rule.findings_for(rows, @now) == []
    end

    test "warning past 8h, critical past 24h — while the builder is ahead" do
      rows = [build_row(), row(adopted_hwm: hwm_hours_ago(10))]
      assert [%{severity: :warning, scope_key: "server4"} = f] = Rule.findings_for(rows, @now)
      assert f.message =~ "10.0h old"

      rows = [build_row(), row(adopted_hwm: hwm_hours_ago(30))]
      assert [%{severity: :critical}] = Rule.findings_for(rows, @now)
    end

    test "quiet when the builder is NOT ahead (idle + equal docs = nothing to ship, age is benign)" do
      rows = [
        build_row(doc_count: 41_000_000, is_indexing: false),
        row(adopted_hwm: hwm_hours_ago(30), doc_count: 41_000_000)
      ]

      assert Rule.findings_for(rows, @now) == []
    end

    test "an indexing builder counts as ahead even at equal doc counts (updates don't change counts)" do
      rows = [
        build_row(doc_count: 41_000_000, is_indexing: true),
        row(adopted_hwm: hwm_hours_ago(10), doc_count: 41_000_000)
      ]

      assert [%{severity: :warning}] = Rule.findings_for(rows, @now)
    end

    test "B-3510: a builder that SHRANK is ahead (legacy deletes, 2026-12-08)" do
      # server7 dropped from ~154M to ~89M docs; server4/5 still served a 46 h
      # old corpus. `>` read that as nothing to ship and resolved the alert.
      rows = [
        build_row(doc_count: 89_000_000, is_indexing: false),
        row(adopted_hwm: hwm_hours_ago(46), doc_count: 154_000_000)
      ]

      assert [%{severity: :critical}] = Rule.findings_for(rows, @now)
    end

    test "B-3510: equal counts but a different facet digest is ahead" do
      rows = [
        build_row(doc_count: 41_000_000, facet_digest: %{"shard" => %{"marks_gold_us" => 14}}),
        row(
          adopted_hwm: hwm_hours_ago(10),
          doc_count: 41_000_000,
          facet_digest: %{"shard" => %{"marks_gold_us" => 13}}
        )
      ]

      assert [%{severity: :warning}] = Rule.findings_for(rows, @now)
    end

    test "a MISSING build row fails visible (treated as ahead)" do
      assert [%{severity: :warning}] =
               Rule.findings_for([row(adopted_hwm: hwm_hours_ago(10))], @now)
    end

    test "a serving row with no adopted_hwm yet is skipped (feed gap, not starvation)" do
      assert Rule.findings_for([build_row(), row(adopted_hwm: nil)], @now) == []
    end

    test "a non-numeric legacy hwm counts as ancient" do
      rows = [build_row(), row(adopted_hwm: "cutover-20260619-185254")]
      assert [%{severity: :critical}] = Rule.findings_for(rows, @now)
    end

    test "per-host findings: only the stale host fires" do
      rows = [
        build_row(),
        row(server_name: "server4", adopted_hwm: hwm_hours_ago(10)),
        row(server_name: "server5", adopted_hwm: hwm_hours_ago(1))
      ]

      assert [%{scope_key: "server4"}] = Rule.findings_for(rows, @now)
    end

    test "standalone/build rows never fire" do
      rows = [
        build_row(adopted_hwm: hwm_hours_ago(100)),
        row(meili_role: :standalone, adopted_hwm: hwm_hours_ago(100))
      ]

      assert Rule.findings_for(rows, @now) == []
    end
  end

  describe "the activation cadence (B-1959)" do
    test "a healthy host at the oldest point of its activation cycle is below the warn" do
      # A host rolls once its served set is more than activation_lag_threshold_ms
      # old, after up to one more ship interval, plus the roll itself (an hour is
      # generous). Raising the threshold must not push that healthy maximum over
      # this rule's 8 h warn, or every cycle would alert.
      alias OpsCenter.ControlPlane.MeiliReplication

      healthy_max_h =
        (MeiliReplication.activation_lag_threshold_ms() + MeiliReplication.ship_interval_ms() +
           3_600_000) /
          3_600_000

      rows = [row(adopted_hwm: hwm_hours_ago(healthy_max_h)), build_row(is_indexing: true)]
      assert Rule.findings_for(rows, @now) == []
    end
  end
end
