defmodule OpsCenter.MissionControlPillTest do
  @moduledoc "B-5112: a project with an update on its way reads :updating, not green or red."
  use ExUnit.Case, async: true

  alias OpsCenter.MissionControl

  @intent %{paused: false}
  @release_waiting %{kind: :release, step: {:waiting_for, "build_agent"}, hold: nil}
  @release_applied %{kind: :release, step: :applied, hold: nil}
  @github %{kind: :github, hold: nil}
  @hold %{kind: :hold, hold: %{decision: :await_swap_ratelimit, until: nil}}

  test "converged with nothing pending stays :ok" do
    assert MissionControl.pill(@intent, [:converged, :converged], nil) == :ok
  end

  test "converged with anything pending is :updating" do
    for p <- [@release_waiting, @release_applied, @github] do
      assert MissionControl.pill(@intent, [:converged], p) == :updating
    end
  end

  test "drift during an applied release step or a known hold is :updating" do
    assert MissionControl.pill(@intent, [:drift, :converged], @release_applied) == :updating
    assert MissionControl.pill(@intent, [:drift], @hold) == :updating
    assert MissionControl.pill(@intent, [:drift], %{@github | hold: @hold.hold}) == :updating
  end

  test "drift with no known reason stays :drift" do
    assert MissionControl.pill(@intent, [:drift], nil) == :drift
    assert MissionControl.pill(@intent, [:drift], @github) == :drift
    assert MissionControl.pill(@intent, [:drift], @release_waiting) == :drift
  end

  test "down, paused and degraded are never hidden behind :updating" do
    assert MissionControl.pill(@intent, [:down], @release_applied) == :down
    assert MissionControl.pill(%{paused: true}, [:converged], @release_applied) == :paused
    assert MissionControl.pill(@intent, [:degraded], @github) == :warn
  end

  test ":updating sorts after :warn and before :paused" do
    rows =
      MissionControl.group_summaries(
        for {slug, pill} <- [{"a", :paused}, {"b", :updating}, {"c", :warn}, {"d", :ok}] do
          %{
            project: %{slug: slug, name: slug, mission_group: nil},
            pill: pill,
            replica_count: 0,
            intent: nil,
            states: [],
            last_updated_at: ~U[2026-12-21 00:00:00Z]
          }
        end
      )

    assert Enum.map(rows, & &1.summary.project.slug) == ~w(c b a d)
  end
end
