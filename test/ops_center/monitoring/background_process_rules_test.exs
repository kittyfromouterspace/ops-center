defmodule OpsCenter.Monitoring.BackgroundProcessRulesTest do
  @moduledoc "B-46: down and flapping findings from BackgroundProcessState rows."
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.BackgroundProcessDown
  alias OpsCenter.Monitoring.Rules.BackgroundProcessFlapping

  @now ~U[2026-12-24 12:00:00Z]

  defp entry(attrs) do
    state =
      Map.merge(
        %{
          server_name: "host-a",
          process_name: "worker",
          supervisor: :up,
          desired: 2,
          running: 2,
          restarts: 0,
          failed: 0,
          last_exit: nil,
          flapping: false,
          error: nil,
          reported_at: DateTime.shift(@now, second: -30),
          degraded_since: nil
        },
        attrs
      )

    %{state: state, project: "example_app"}
  end

  test "healthy: nothing" do
    assert [] = BackgroundProcessDown.findings([entry(%{})], @now)
    assert [] = BackgroundProcessFlapping.findings([entry(%{})], @now)
  end

  test "below declared: fires after 2 minutes, not before" do
    assert [] =
             BackgroundProcessDown.findings(
               [entry(%{running: 1, degraded_since: DateTime.shift(@now, minute: -1)})],
               @now
             )

    assert [%{scope_key: "example_app:host-a:worker", message: msg}] =
             BackgroundProcessDown.findings(
               [entry(%{running: 1, degraded_since: DateTime.shift(@now, second: -150)})],
               @now
             )

    assert msg =~ "1/2"
  end

  test "an older host agent never read: fires with the reason" do
    e =
      entry(%{
        supervisor: :unreachable,
        running: 0,
        reported_at: nil,
        degraded_since: DateTime.shift(@now, minute: -5),
        error: ":host_lacks_process_support"
      })

    assert [%{message: msg}] = BackgroundProcessDown.findings([e], @now)
    assert msg =~ "host_lacks_process_support"
  end

  test "stale state (the sync stopped): fires" do
    assert [%{message: msg}] =
             BackgroundProcessDown.findings(
               [entry(%{reported_at: DateTime.shift(@now, second: -400)})],
               @now
             )

    assert msg =~ "not refreshed"
  end

  test "paused or not placed here (desired 0): never" do
    e =
      entry(%{
        desired: 0,
        running: 0,
        degraded_since: DateTime.shift(@now, minute: -15),
        flapping: true
      })

    assert [] = BackgroundProcessDown.findings([e], @now)
    assert [] = BackgroundProcessFlapping.findings([e], @now)
  end

  test "flapping fires with the failure count and exit code" do
    assert [%{message: msg}] =
             BackgroundProcessFlapping.findings(
               [entry(%{flapping: true, failed: 5, last_exit: 1})],
               @now
             )

    assert msg =~ "5 failed"
    assert msg =~ "exit 1"
  end
end
