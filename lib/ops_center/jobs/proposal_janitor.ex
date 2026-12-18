defmodule OpsCenter.Jobs.ProposalJanitor do
  @moduledoc """
  B-3464/B-3465 follow-up: the daily janitor for `agent_action_proposals`
  stuck in `:awaiting_approval`.

  Two passes, in this order:

    1. **Policy pass** — every still-pending proposal goes through
       `AutoApprove.apply/1`, which graduates the ones the current policy
       approves (B-1611 rules: the no-fix dependency acks, the standing
       human-owned acks, dry runs, replayed applies, wave reboots, unit
       restarts, image rebuilds). This is the retroactive graduation for
       proposals created before a rule landed or before the mode flipped —
       the predicates are fact-based (alert type, ledger verdict, age,
       deferral guards), so an untagged proposal classifies the same as a
       tagged one.

    2. **Stale pass** — anything STILL `:awaiting_approval` older than
       `@stale_days` is rejected with a legible reason, so the approvals
       board cannot accumulate dead cards the way the 2026-11-15 needrestart
       campaign did (proposals re-flagged by the SRE for weeks while nobody
       actioned the card).

  Leader-only via the cron; `max_attempts: 1` because both passes are
  idempotent (`apply/1` is a no-op for non-matching proposals and the stale
  query re-reads state).
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Domain.AgentActionProposal

  require Ash.Query
  require Logger

  @stale_days 7
  @reject_reason "stale — awaiting approval for more than #{@stale_days} days (B-3464 janitor)"

  @impl Oban.Worker
  def perform(_job) do
    pending = pending_proposals()

    Enum.each(pending, fn proposal ->
      case AutoApprove.apply(proposal) do
        %AgentActionProposal{status: :approved} = approved ->
          Logger.info("proposal janitor: policy-approved #{approved.tool_name} proposal #{approved.id}")

        _ ->
          :ok
      end
    end)

    supersede_stale()
    :ok
  rescue
    e ->
      Logger.warning("proposal janitor failed: #{Exception.message(e)}")
      :ok
  end

  defp pending_proposals do
    AgentActionProposal
    |> Ash.Query.filter(status == ^:awaiting_approval)
    |> Ash.read!(authorize?: false)
  end

  defp supersede_stale do
    cutoff = DateTime.shift(DateTime.utc_now(), day: -@stale_days)

    stale =
      AgentActionProposal
      |> Ash.Query.filter(status == ^:awaiting_approval and inserted_at < ^cutoff)
      |> Ash.read!(authorize?: false)

    for proposal <- stale do
      case Ash.update(proposal, %{approval_reason: @reject_reason},
             action: :reject,
             authorize?: false
           ) do
        {:ok, _} ->
          Logger.info("proposal janitor: rejected stale proposal #{proposal.id} (#{proposal.tool_name})")

        {:error, reason} ->
          Logger.warning("proposal janitor: could not reject stale proposal #{proposal.id}: #{inspect(reason)}")
      end
    end

    :ok
  end
end
