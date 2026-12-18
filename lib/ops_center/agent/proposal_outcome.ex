defmodule OpsCenter.Agent.ProposalOutcome do
  @moduledoc """
  B-2493: what a FAILED action proposal's outcome actually means.

  `AgentActionProposal.outcome` is free text, and counting every `:failed` row
  as an automation failure inflated the numbers: on 2026-11-04 most "failed"
  proposals were acks on alerts that had already resolved. Classes, read from
  the outcome text (measured against every failed row in prod that day):

    * `:stale_target` — the target was gone or no longer needed the action by
      dispatch time: the alert row no longer exists (`Query.NotFound`), the id
      was invalid, the host owes nothing at that rung any more (`no_rung`), or
      the unit is no longer owed a restart. Not a failure of the automation.
    * `:refused` — a dispatch guard said no to a live target: a swap in flight,
      a blocked plan, a missing server. The
      work is still owed; someone has to look.
    * `:error` — anything else (an RPC down, apt failing in the simulation).
  """

  @type class :: :stale_target | :refused | :error

  @stale [
    ~r/Query\.NotFound/,
    ~r/InvalidArgument\{field: :id/,
    # B-2498: `no_rung` always means the host owes nothing at that rung any more.
    ~r/:no_rung, /,
    ~r/:unit_not_owed/
  ]

  @refused ~r/refused:/

  @doc "Classify a failed proposal's outcome text (pure). nil for a non-failure."
  @spec classify(String.t() | nil) :: class() | nil
  def classify(nil), do: nil

  def classify(outcome) when is_binary(outcome) do
    cond do
      Enum.any?(@stale, &Regex.match?(&1, outcome)) -> :stale_target
      Regex.match?(@refused, outcome) -> :refused
      true -> :error
    end
  end
end
