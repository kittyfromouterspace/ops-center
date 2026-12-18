defmodule OpsCenter.Agent.Proposals do
  @moduledoc """
  Agent proposal boundary for B-226.

  This module records and reviews proposed actions only. It does not execute
  infrastructure mutations; B-227 owns execution and must re-check policy.
  """

  alias OpsCenter.Domain.AgentActionProposal

  def recent(actor, limit \\ 12) do
    case AgentActionProposal.recent(actor: actor) do
      {:ok, proposals} -> Enum.take(proposals, limit)
      _ -> []
    end
  end

  def create(attrs, actor) do
    AgentActionProposal.create_proposal(normalize_attrs(attrs), actor: actor)
  end

  @doc """
  Author a proposal on behalf of the (non-admin) ops-agent MCP identity (B-545 /
  create-side). Runs the create privileged — the deterministic `Policy` gate that
  the create action applies (guarded → :awaiting_approval, observe → :draft,
  forbidden/unknown → :rejected) is the authorization, exactly like the dispatch
  side. `author` is stamped as `created_by_*`. Approval stays a separate human
  action; this can never produce an :approved proposal.
  """
  def author(attrs, author) do
    AgentActionProposal.create_proposal(normalize_attrs(attrs), actor: author, authorize?: false)
  end

  def approve(proposal, reason, actor) do
    AgentActionProposal.approve(proposal, reason, actor: actor)
  end

  def reject(proposal, reason, actor) do
    AgentActionProposal.reject(proposal, reason, actor: actor)
  end

  def mark_outcome_feedback(proposal, feedback, actor) do
    AgentActionProposal.mark_outcome_feedback(proposal, feedback, actor: actor)
  end

  def memory_refs_from_sources(sources) when is_list(sources) do
    Enum.map(sources, fn source ->
      %{
        "source_id" => Map.get(source, :source_id),
        "source_link" => Map.get(source, :source_link),
        "title" => Map.get(source, :title),
        "entry_type" => source |> Map.get(:entry_type) |> stringify(),
        "score" => Map.get(source, :score)
      }
    end)
  end

  def memory_refs_from_sources(_sources), do: []

  defp normalize_attrs(attrs) do
    attrs
    |> Map.new()
    |> Map.update(:tool_name, nil, &stringify/1)
    |> Map.update(:tool_args, %{}, &(&1 || %{}))
    |> Map.update(:memory_refs, [], &(&1 || []))
  end

  defp stringify(nil), do: nil
  defp stringify(value) when is_binary(value), do: value
  defp stringify(value) when is_atom(value), do: Atom.to_string(value)
  defp stringify(value), do: to_string(value)
end
