defmodule OpsCenter.Monitoring.EvaluateRulesTest do
  @moduledoc """
  B-447: one rule hanging must cost its own budget, never the whole tick.

  Before the per-rule budget, a single `evaluate/0` that blocked forever
  (DiskHigh's unbounded metrics read) wedged `evaluate_all/
  evaluate_cross_project` and silently killed ALL alert dispatch for a
  week — `safe_evaluate`'s rescue/catch guards crashes, not hangs.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.RuleEvaluateTimeout

  defmodule OkRule do
    @moduledoc false
    def evaluate do
      [
        %Finding{
          rule_module: __MODULE__,
          scope_key: "ok",
          severity: :info,
          message: "fine"
        }
      ]
    end
  end

  defmodule HangingRule do
    @moduledoc false
    def evaluate, do: Process.sleep(:infinity)
  end

  defmodule RaisingRule do
    @moduledoc false
    def evaluate, do: raise("boom")
  end

  defmodule ExitingRule do
    @moduledoc false
    def evaluate, do: exit(:i_am_out)
  end

  test "a hanging rule is killed and replaced by a rule_evaluate_timeout finding; others still evaluate" do
    findings =
      Monitoring.evaluate_rules([OkRule, HangingRule, OkRule], timeout_ms: 100)

    assert Enum.count(findings, &(&1.rule_module == OkRule)) == 2

    assert [timeout] = Enum.filter(findings, &(&1.rule_module == RuleEvaluateTimeout))
    assert timeout.scope_key == "hanging_rule"
    assert timeout.severity == :warning
    assert timeout.message =~ "HangingRule"
    assert timeout.metadata["timeout_ms"] == 100
  end

  test "a raising rule contributes nothing and does not stop the others" do
    findings = Monitoring.evaluate_rules([RaisingRule, OkRule], timeout_ms: 1_000)

    assert [%Finding{rule_module: OkRule}] = findings
  end

  test "an exiting rule contributes nothing and does not stop the others" do
    findings = Monitoring.evaluate_rules([ExitingRule, OkRule], timeout_ms: 1_000)

    assert [%Finding{rule_module: OkRule}] = findings
  end

  test "two hanging rules raise two distinct scoped findings" do
    defmodule OtherHangingRule do
      @moduledoc false
      def evaluate, do: Process.sleep(:infinity)
    end

    findings =
      Monitoring.evaluate_rules([HangingRule, OtherHangingRule], timeout_ms: 100)

    scopes = findings |> Enum.map(& &1.scope_key) |> Enum.sort()
    assert scopes == ["hanging_rule", "other_hanging_rule"]
  end

  test "the timeout budget bounds wall time — a hanging rule does not serialize the tick" do
    {micros, findings} =
      :timer.tc(fn ->
        Monitoring.evaluate_rules([HangingRule, OkRule, OkRule, OkRule], timeout_ms: 200)
      end)

    # Rules run concurrently: total should be ~one budget, not budget × rules.
    assert micros < 2_000_000
    assert Enum.count(findings, &(&1.rule_module == OkRule)) == 3
  end

  test "RuleEvaluateTimeout is a registered rule so full dispatch can resolve its alerts" do
    assert RuleEvaluateTimeout in OpsCenter.Monitoring.Registry.rules()
    assert RuleEvaluateTimeout.evaluate() == []
  end

  describe "evaluate_rules_with_skips/2 (2026-08-27 flap fix)" do
    test "a raising rule is reported as skipped, not silently empty" do
      {findings, skipped} =
        Monitoring.evaluate_rules_with_skips([RaisingRule, OkRule], timeout_ms: 1_000)

      assert RaisingRule in skipped
      refute OkRule in skipped
      assert Enum.count(findings, &(&1.rule_module == OkRule)) == 1
    end

    test "an exiting rule is reported as skipped" do
      {_findings, skipped} =
        Monitoring.evaluate_rules_with_skips([ExitingRule], timeout_ms: 1_000)

      assert ExitingRule in skipped
    end

    test "a hanging rule is skipped AND still emits its timeout finding" do
      {findings, skipped} = Monitoring.evaluate_rules_with_skips([HangingRule], timeout_ms: 100)

      assert HangingRule in skipped
      assert Enum.any?(findings, &(&1.rule_module == RuleEvaluateTimeout))
    end

    test "healthy rules produce an empty skip set" do
      {_findings, skipped} =
        Monitoring.evaluate_rules_with_skips([OkRule, OkRule], timeout_ms: 1_000)

      assert skipped == []
    end
  end
end
