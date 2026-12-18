defmodule OpsCenter.Insight.Correlator.Rules.SameAdvisory do
  @moduledoc """
  B-2480 rule `same_advisory`: alerts naming the same advisory are one
  situation, however many projects carry the vulnerable package.

  The board raises a `dep_vulnerable` alert per (project, package), so one
  advisory in three projects is three rows; the remediation, and the decision
  about it, is one. Edges chain every member to the alphabetically first one;
  `numbers` carries the advisory id and the member count.
  """

  alias OpsCenter.Insight.Signals

  @spec edges([map()], map(), [map()]) :: [map()]
  def edges(observations, _graph, _changes \\ []) do
    observations
    |> Enum.flat_map(fn o -> Enum.map(Signals.advisory_ids(o.metadata), &{&1, o}) end)
    |> Enum.group_by(fn {adv, _} -> adv end, fn {_, o} -> o end)
    |> Enum.flat_map(fn
      {_adv, [_one]} ->
        []

      {adv, members} ->
        [anchor | rest] = Enum.sort_by(members, & &1.id)
        numbers = %{"advisory" => adv, "members" => length(members)}
        Enum.map(rest, &%{rule: "same_advisory", from: anchor.id, to: &1.id, numbers: numbers})
    end)
  end
end
