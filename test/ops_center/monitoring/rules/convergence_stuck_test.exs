defmodule OpsCenter.Monitoring.Rules.ConvergenceStuckTest do
  @moduledoc """
  B-778: the stuck threshold must be the RECONCILER's budget for that phase,
  not a monitoring-local constant.

  The regression these guard: on 2026-07-28 this rule paged critical for
  `example_app: server5:swap_drain` while the reconciler was mid-way through a
  normal `:drain_when_idle` hold, counting down against `max_drain_seconds`
  (3600 s) — a 6× disagreement about the meaning of "stuck", on a designed-for
  state, at page severity.

  Not `async: true`: the config-follows test mutates `:max_drain_seconds`,
  which is global.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.ControlPlane.Reconciler
  alias OpsCenter.Monitoring.Rules.ConvergenceStuck

  @project_id "proj-1"
  @server_id "srv-5"

  setup do
    original = Application.get_env(:ops_center, :max_drain_seconds)

    on_exit(fn ->
      case original do
        nil -> Application.delete_env(:ops_center, :max_drain_seconds)
        value -> Application.put_env(:ops_center, :max_drain_seconds, value)
      end
    end)

    :ok
  end

  defp attempt(phase, seconds_ago, opts \\ []) do
    %{
      project_id: @project_id,
      server_id: @server_id,
      phase: phase,
      target_version: "03d170b87ca325f3",
      error: Keyword.get(opts, :error),
      last_phase_at: DateTime.shift(DateTime.utc_now(), second: -seconds_ago)
    }
  end

  defp projects(rollout_strategy) do
    %{@project_id => %{id: @project_id, slug: "example_app", rollout_strategy: rollout_strategy}}
  end

  defp intents(opts) do
    %{
      @project_id => %{
        project_id: @project_id,
        paused: Keyword.get(opts, :paused, false),
        health_check_grace_seconds: Keyword.get(opts, :health_check_grace_seconds)
      }
    }
  end

  defp servers do
    %{@server_id => %{id: @server_id, name: "server5"}}
  end

  defp findings(attempts, rollout_strategy, opts \\ []) do
    ConvergenceStuck.findings_from(
      attempts,
      projects(rollout_strategy),
      intents(opts),
      servers(),
      multiplier: 1.0
    )
  end

  describe "swap_drain on a :drain_when_idle project" do
    test "inside max_drain_seconds → NO finding (the 2026-07-28 false page)" do
      # 20 min into a 60 min drain budget. Pre-B-778 this paged at 10 min.
      assert findings([attempt(:swap_drain, 1_200)], :drain_when_idle) == []
    end

    test "just inside the force-reap grace → still no finding" do
      # max_drain (3600) + force_reap_grace (120) = 3720 s budget.
      assert findings([attempt(:swap_drain, 3_700)], :drain_when_idle) == []
    end

    test "past max_drain_seconds + grace → critical finding" do
      # The reconciler has already force-reaped by here, so still sitting in
      # this phase IS genuinely stuck.
      assert [finding] = findings([attempt(:swap_drain, 4_000)], :drain_when_idle)
      assert finding.severity == :critical
      assert finding.scope_key == "example_app"
      assert finding.message =~ "server5:swap_drain"
    end

    test "a drain hold carrying an error gets the flat floor, not the drain budget" do
      # SwapAttempt.error is cleared on every successful :advance_phase, so a
      # non-nil error means THIS phase is failing right now — not a healthy hold.
      assert [finding] =
               findings([attempt(:swap_drain, 700, error: ":enospc")], :drain_when_idle)

      assert finding.message =~ "server5:swap_drain"
      assert [%{last_swap_error: ":enospc"}] = finding.metadata["stuck_replicas"]
    end
  end

  describe "budget follows the reconciler's own knob" do
    test "lowering MAX_DRAIN_SECONDS moves the alert with it" do
      Application.put_env(:ops_center, :max_drain_seconds, 300)
      assert Reconciler.max_drain_seconds() == 300

      # 700 s in. The derived budget is max(600, 300 + 120) = 600 (the floor),
      # so this now fires where it did not at the 3600 s default.
      assert [_finding] = findings([attempt(:swap_drain, 700)], :drain_when_idle)
    end

    test "raising MAX_DRAIN_SECONDS extends the alert with it" do
      Application.put_env(:ops_center, :max_drain_seconds, 7_200)

      assert findings([attempt(:swap_drain, 7_000)], :drain_when_idle) == []
      assert [_finding] = findings([attempt(:swap_drain, 7_400)], :drain_when_idle)
    end
  end

  describe "unchanged behaviour (regression guards)" do
    test "a :standard project in swap_drain still fires at the flat 600 s" do
      assert findings([attempt(:swap_drain, 1_200)], :standard) != []
      assert findings([attempt(:swap_drain, 500)], :standard) == []
    end

    test "swap_start_new is untouched by the drain budget on either strategy" do
      assert [_] = findings([attempt(:swap_start_new, 700)], :drain_when_idle)
      assert [_] = findings([attempt(:swap_start_new, 700)], :standard)
      assert findings([attempt(:swap_start_new, 500)], :drain_when_idle) == []
    end

    test "a paused project never produces a finding" do
      assert findings([attempt(:swap_drain, 10_000)], :drain_when_idle, paused: true) == []
    end

    test "nil last_phase_at is still treated as stuck" do
      attempt = %{attempt(:swap_drain, 0) | last_phase_at: nil}
      assert [finding] = findings([attempt], :drain_when_idle)
      assert finding.message =~ "unknown elapsed"
    end
  end

  describe "swap_health_check_new budget" do
    test "today's 300 s grace stays at the 600 s floor — no behaviour change" do
      assert ConvergenceStuck.phase_budget_seconds(
               attempt(:swap_health_check_new, 0),
               %{rollout_strategy: :standard},
               %{health_check_grace_seconds: 300}
             ) == 600
    end

    test "a grace above the floor extends the budget (future-proofing guard)" do
      assert ConvergenceStuck.phase_budget_seconds(
               attempt(:swap_health_check_new, 0),
               %{rollout_strategy: :standard},
               %{health_check_grace_seconds: 900}
             ) == 1_020
    end
  end

  describe "the finding explains which budget was applied" do
    test "message and metadata name the budget and elapsed" do
      assert [finding] = findings([attempt(:swap_drain, 4_000)], :drain_when_idle)
      assert finding.message =~ "66m/62m budget"

      assert [%{budget_seconds: 3_720, elapsed_seconds: elapsed}] =
               finding.metadata["stuck_replicas"]

      assert elapsed >= 4_000
    end
  end

  describe "the derived budget can only extend, never shorten" do
    test "every phase/strategy combination is at least the flat floor" do
      for phase <- [
            :swap_start_new,
            :swap_health_check_new,
            :swap_wait_haproxy,
            :swap_drain,
            :swap_reap_old
          ],
          strategy <- [:standard, :drain_when_idle] do
        budget =
          ConvergenceStuck.phase_budget_seconds(
            attempt(phase, 0),
            %{rollout_strategy: strategy},
            %{health_check_grace_seconds: nil}
          )

        assert budget >= 600, "#{phase}/#{strategy} produced a budget below the floor: #{budget}"
      end
    end
  end
end
