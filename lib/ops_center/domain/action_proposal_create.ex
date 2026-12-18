defmodule OpsCenter.Domain.ActionProposalCreate do
  @moduledoc """
  `create_action_proposal` — the create-side mirror of `dispatch_approved_action`
  (B-545 / consolidation §5, "The create side mirrors the dispatch side").

  The agent owns the *timing and content* of a proposal; the control plane owns
  the *approval + audit artifact*. So the proposal that later becomes a dispatch
  approval-token is an ops_center-recorded `AgentActionProposal`, AUTHORED by the
  agent through this deterministic MCP tool — not created inside the
  self-modifying Lua runtime. The full flow:

      agent diagnoses → create_action_proposal (draft | awaiting_approval)
      → human approves via `approve_action_proposal` over MCP (B-1570; the coding-agent service dashboard's /approvals page — the XMPP bridge and the /agent LiveView are both retired)
      → agent dispatch_approved_action(proposal_id)

  Safety, all deterministic and server-side (never trusting the agent):

    * CLASSIFY, NEVER APPROVE — the proposal's status/risk/policy_result are
      derived by `Policy.classify_proposal/1`, exactly as B-226 does: a guarded
      ops action lands `:awaiting_approval`, a read-only observation `:draft`, a
      forbidden or unknown/reconciler-owned tool `:rejected`. This tool can NEVER
      mint an `:approved` proposal — approval stays a human action, and an
      `:approved` proposal is the only thing `dispatch_approved_action` will run.
    * WRITES A PROPOSAL ONLY — it creates one `AgentActionProposal` row and
      touches no infrastructure. Its own policy is `actor_present` (so the
      deliberately non-admin ops-agent key can reach it); the classification, and
      then the human approval + allow-list on the dispatch side, are the gates.
    * DEDUP — a natural key over {trigger_type, trigger_id, tool_name} collapses
      repeated shadow runs: a repeat resolves to the existing proposal and returns
      it, rather than erroring or piling up duplicates.
    * ATTRIBUTION — the author is stamped as `created_by_*` from the MCP API-key
      identity (mirrors the dispatch side's `executed_by_*`).

  No data layer: this resource exists only to host the generic MCP action, which
  delegates to `OpsCenter.Agent.Proposals.author/2`.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Executor
  alias OpsCenter.Agent.ProposalRefs
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.AgentActionProposal

  require Ash.Query

  actions do
    action :propose, :map do
      description """
      Author an operational-action proposal for a human to approve, then later
      dispatch via dispatch_approved_action. ops_center classifies it SERVER-SIDE:
      a guarded action lands awaiting approval, a read-only observation as a draft,
      a forbidden/unknown/reconciler-owned action is rejected. The author can never
      approve; approval is a human action, except a guarded tool an operator has
      GRADUATED (B-1611, AGENT_AUTO_APPROVE_MODE=authoritative + listed), which policy
      approves — see policy_result.auto_approve. Repeated
      calls for the same {trigger_type, trigger_id, tool_name} return the existing
      proposal instead of duplicating it. Returns {proposal_id, status, risk_level,
      policy_result, deduplicated}, or a legible refusal.
      """

      argument :trigger_type, :string do
        allow_nil? false
        description ~s(What prompted the proposal, e.g. "alert" | "log_finding" | "manual".)
      end

      argument :trigger_id, :string do
        allow_nil? true

        description "Stable id of the trigger (e.g. the alert id). Together with trigger_type + tool_name it forms the dedup key; omit for one-off manual proposals (no dedup)."
      end

      argument :diagnosis, :string do
        allow_nil? true
        description "The agent's diagnosis / reasoning behind the proposed action."
      end

      argument :proposed_action, :string do
        allow_nil? false
        description "Human-readable description of the action being proposed."
      end

      argument :tool_name, :string do
        allow_nil? false

        description "The action to later dispatch, e.g. \"acknowledge_alert\". Classification is by this name; only the allow-listed set can ever be approved + dispatched."
      end

      argument :tool_args, :map do
        allow_nil? true

        description "Arguments the later dispatch will pass to tool_name (e.g. %{\"alert_id\" => ...})."
      end

      argument :scope_key, :string do
        allow_nil? true
        description "Optional scope tag, e.g. \"project:web\"."
      end

      argument :memory_refs, {:array, :map} do
        allow_nil? true
        description "Optional supporting memory/source references."
      end

      run fn input, context ->
        do_propose(input.arguments, context.actor)
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      # B-4845: only an admin or a flagged agent principal may REACH the tool.
      # Inside, the deterministic policy classification, the allow-list and the
      # approval are the gate (the run function is privileged). Policy
      # auto-approval can execute a proposal without a human, so any other key
      # (:user, :mission_user) must not be able to author or dispatch. The
      # agent's key stays non-admin so it cannot reach the admin-gated
      # reconciler tools directly.
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if actor_attribute_equals(:agent_principal, true)
    end
  end

  # --- create flow ----------------------------------------------------------

  defp do_propose(args, actor) do
    trigger_type = args.trigger_type
    trigger_id = args[:trigger_id]
    tool_name = args.tool_name

    case find_existing(trigger_type, trigger_id, tool_name) do
      {:ok, existing} ->
        {:ok, result(existing, true)}

      :none ->
        create_new(args, actor, trigger_type, trigger_id, tool_name)
    end
  end

  defp create_new(args, actor, trigger_type, trigger_id, tool_name) do
    tool_args = normalize_tool_args(args[:tool_args] || %{})

    case missing_args(tool_name, tool_args) do
      [] ->
        # B-2457: the alert / finding it names must exist now, not after a
        # human has approved it.
        case ProposalRefs.resolve(tool_name, tool_args) do
          {:ok, tool_args} ->
            author(args, actor, trigger_type, trigger_id, tool_name, tool_args)

          {:error, message} ->
            {:error, tool_error(message <> " Nothing was authored — call again with it.")}
        end

      missing ->
        {:error,
         tool_error(
           "tool_args for #{tool_name} must include #{Enum.join(Executor.required_args(tool_name), ", ")} " <>
             "(missing: #{Enum.join(missing, ", ")}). Nothing was authored — call again with them."
         )}
    end
  end

  @doc false
  # The agent's most common slip (B-1683): `host` where the dispatcher reads
  # `server`. Mapped only when `server` is absent; nothing else is rewritten.
  def normalize_tool_args(%{} = args) do
    case {Map.get(args, "server"), Map.get(args, "host")} do
      {nil, host} when is_binary(host) and host != "" ->
        args |> Map.delete("host") |> Map.put("server", host)

      _ ->
        args
    end
  end

  def normalize_tool_args(other), do: other

  @doc false
  def missing_args(tool_name, tool_args) do
    Enum.filter(Executor.required_args(tool_name), fn key ->
      case tool_args do
        %{} -> Map.get(tool_args, key) in [nil, "", []]
        _ -> true
      end
    end)
  end

  defp author(args, actor, trigger_type, trigger_id, tool_name, tool_args) do
    attrs = %{
      trigger_type: trigger_type,
      trigger_id: trigger_id,
      scope_key: args[:scope_key],
      diagnosis: args[:diagnosis],
      proposed_action: args.proposed_action,
      tool_name: tool_name,
      tool_args: tool_args,
      memory_refs: args[:memory_refs] || []
    }

    case Proposals.author(attrs, actor) do
      {:ok, proposal} ->
        # Defence in depth: AUTHORING must never mint an approved proposal. The
        # only non-human approval is B-1611's graduation, applied after this
        # check, by policy, to a listed tool.
        if proposal.status == :approved do
          {:error, tool_error("refusing to author an already-approved proposal; approval is a human action")}
        else
          {:ok, proposal |> AutoApprove.apply() |> result(false)}
        end

      {:error, error} ->
        # A concurrent shadow run may have created the same dedup key between our
        # lookup and insert; resolve to that existing proposal instead of erroring.
        case find_existing(trigger_type, trigger_id, tool_name) do
          {:ok, existing} -> {:ok, result(existing, true)}
          :none -> {:error, tool_error("could not author proposal: #{describe(error)}")}
        end
    end
  end

  # Load any existing proposal for this natural dedup key (privileged — the
  # non-admin ops-agent key cannot read the admin-gated resource).
  defp find_existing(trigger_type, trigger_id, tool_name) do
    case AgentActionProposal.dedup_key(trigger_type, trigger_id, tool_name) do
      nil ->
        :none

      key ->
        AgentActionProposal
        |> Ash.Query.filter(dedup_key == ^key)
        |> Ash.Query.sort(inserted_at: :desc)
        |> Ash.Query.limit(1)
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, [proposal | _]} -> {:ok, proposal}
          _ -> :none
        end
    end
  rescue
    _ -> :none
  end

  defp result(proposal, deduplicated?) do
    %{
      "status" => "ok",
      "proposal_id" => proposal.id,
      "proposal_status" => to_string(proposal.status),
      "risk_level" => to_string(proposal.risk_level),
      "policy_result" => proposal.policy_result,
      "tool_name" => proposal.tool_name,
      "created_by" => proposal.created_by_email,
      "deduplicated" => deduplicated?
    }
  end

  # Wrap a message as an InvalidArgument so AshAi renders it for MCP clients
  # (a plain-string error becomes an opaque "unexpected error occurred").
  defp tool_error(message) do
    Ash.Error.Action.InvalidArgument.exception(field: :tool_name, message: message)
  end

  defp describe(error) when is_binary(error), do: error

  defp describe(%{__struct__: _} = error) do
    Exception.message(error)
  rescue
    _ -> inspect(error)
  end

  defp describe(error), do: inspect(error)
end
