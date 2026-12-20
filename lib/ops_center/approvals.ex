defmodule OpsCenter.Approvals do
  @moduledoc """
  The approvals screen's view of `AgentActionProposal` (B-5057).

  Every decision goes through the resource's own actions (`:approve` /
  `:reject`: policy, mandatory reason, no self-approval, `approved_by_*`
  stamping, `:approvals` broadcast) and `ActionDispatch :dispatch` (the only
  executor, which re-validates server-side), with the human as actor.
  Errors come back as one readable sentence for a flash.
  """

  alias OpsCenter.Agent.Policy
  alias OpsCenter.Domain.ActionDispatch
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.Alert

  require Ash.Query

  @uuid ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

  @doc "Proposals waiting for a human, as the actor may see them."
  @spec pending(map()) :: [AgentActionProposal.t()]
  def pending(actor), do: visible(:awaiting_approval, actor)

  @doc """
  Approved proposals that still have an action to run. Approval-only gates
  (a reboot wave) stay `:approved` by design and are left out.
  """
  @spec approved_undispatched(map()) :: [AgentActionProposal.t()]
  def approved_undispatched(actor), do: :approved |> visible(actor) |> Enum.reject(&Policy.approval_only?/1)

  @doc "How many proposals wait for the actor (the sidebar badge)."
  @spec pending_count(map()) :: non_neg_integer()
  def pending_count(actor) do
    AgentActionProposal
    |> Ash.Query.for_read(:visible, %{status: :awaiting_approval})
    |> Ash.count(actor: actor)
    |> case do
      {:ok, n} -> n
      _ -> 0
    end
  end

  @doc """
  Alert-triggered proposals whose alert has since resolved:
  `%{proposal_id => resolved_at}`. The alert is the bare trigger id, or the
  `alert-<id>` suffix of a host-updates trigger.
  """
  @spec moot([AgentActionProposal.t()]) :: %{String.t() => DateTime.t()}
  def moot(proposals) do
    by_alert =
      for p <- proposals,
          p.trigger_type == "alert",
          alert_id = trigger_alert(p.trigger_id),
          do: {alert_id, p.id}

    ids = by_alert |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    resolved =
      if ids == [] do
        %{}
      else
        Alert
        |> Ash.Query.filter(id in ^ids and status == :resolved)
        |> Ash.Query.select([:id, :resolved_at])
        |> Ash.read!(authorize?: false)
        |> Map.new(&{&1.id, &1.resolved_at})
      end

    for {alert_id, pid} <- by_alert, Map.has_key?(resolved, alert_id), into: %{} do
      {pid, resolved[alert_id]}
    end
  end

  @doc false
  def trigger_alert(trigger_id) when is_binary(trigger_id) do
    candidate =
      case Regex.run(~r{/alert-([^/]+)$}, trigger_id) do
        [_, id] -> id
        nil -> trigger_id
      end

    if Regex.match?(@uuid, candidate), do: candidate
  end

  def trigger_alert(_), do: nil

  @doc "Approve with a reason, as the actor."
  @spec approve(String.t(), String.t() | nil, map()) ::
          {:ok, AgentActionProposal.t()} | {:error, String.t()}
  def approve(id, reason, actor), do: decide(id, :approve, reason, actor)

  @doc "Reject with a reason, as the actor."
  @spec reject(String.t(), String.t() | nil, map()) ::
          {:ok, AgentActionProposal.t()} | {:error, String.t()}
  def reject(id, reason, actor), do: decide(id, :reject, reason, actor)

  @doc "Run an approved proposal through `ActionDispatch :dispatch`."
  @spec dispatch(String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def dispatch(id, actor) do
    ActionDispatch
    |> Ash.ActionInput.for_action(:dispatch, %{proposal_id: id}, actor: actor)
    |> Ash.run_action()
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, error} -> {:error, message(error)}
    end
  end

  @doc "The one-click path: approve, then dispatch."
  @spec approve_and_dispatch(String.t(), String.t() | nil, map()) ::
          {:ok, map()} | {:error, String.t()}
  def approve_and_dispatch(id, reason, actor) do
    with {:ok, _} <- approve(id, reason, actor) do
      case dispatch(id, actor) do
        {:ok, result} -> {:ok, result}
        {:error, msg} -> {:error, "approved, but the dispatch was refused: " <> msg}
      end
    end
  end

  defp decide(id, action, reason, actor) do
    reason = String.trim(reason || "")

    with :ok <- if(reason == "", do: {:error, "a reason is required"}, else: :ok),
         {:ok, proposal} <- fetch(id, actor) do
      proposal
      |> Ash.Changeset.for_update(action, %{approval_reason: reason}, actor: actor)
      |> Ash.update()
      |> case do
        {:ok, updated} -> {:ok, updated}
        {:error, error} -> {:error, message(error)}
      end
    end
  end

  defp fetch(id, actor) do
    case AgentActionProposal.get(id, actor: actor) do
      {:ok, proposal} -> {:ok, proposal}
      {:error, _} -> {:error, "no such proposal (or not visible to you)"}
    end
  end

  defp visible(status, actor) do
    case AgentActionProposal.visible(%{status: status}, actor: actor) do
      {:ok, rows} -> rows
      _ -> []
    end
  end

  defp message(%{errors: [first | _]}), do: message(first)
  defp message(%{message: msg}) when is_binary(msg), do: msg
  defp message(error) when is_exception(error), do: Exception.message(error)
  defp message(other), do: inspect(other)
end
