defmodule OpsCenter.Domain.ActionDispatch do
  @moduledoc """
  `dispatch_approved_action` — the single, gated, deterministic infra-mutation
  entry point for the ops agent (B-544 / OC-C, manifest §4 / consolidation §5).

  This is the ONLY path by which the (external, self-modifying) the coding-agent service ops
  Lua agent can cause an ops_center mutation. It is a deterministic MCP tool, not
  agent code; ops_center re-validates everything server-side and executes.

    * ALLOW-LIST — only the B-227 proven-safe set (`acknowledge_alert`,
      `extend_alert_ack`, `attach_log_finding_diagnosis`, i.e.
      `Policy.executable_tools/0`) can ever dispatch. Enforced by
      `Policy.executable_proposal?/1`. Reconciler-owned actions (desired-version
      change, pause/resume, ansible apply, ssh, raw Fusebox RPC) are unreachable:
      such a proposal can be neither classified as guarded, nor approved, nor
      allow-listed — three independent refusals.
    * APPROVAL-TOKEN GATE — the caller passes `proposal_id`, a reference to an
      `AgentActionProposal`. One way it reaches an approved state: a human admin
      approved it (`:approved`) — since B-1570 via the MCP tools `approve_action_proposal` / `reject_action_proposal` (surfaced in the coding-agent service dashboard's /approvals page; the old /agent LiveView is gone with B-1169).

      B-1063: there used to be a second way — an `approval_token` proving the run
      owner had approved over XMPP, which ops_center verified and recorded on the
      caller's behalf. That bridge is retired with the XMPP off-boarding. It is a
      tightening: the token could stand in for a human approval, and it had never
      actually functioned as a human path (no human account ever held an
      `xmpp_jid`). Supplying a token now yields an explicit refusal.
      Either way ops_center re-loads and re-validates, server-side (see
      `validate_approval/1`), that it is `:approved`, human-bound
      (`approved_by_user_id` + `approval_reason`), allow-listed, and fresh before
      dispatching. A missing / unapproved / stale / already-consumed approval — or
      any token verification failure — is refused (fail-safe: a bad token never
      dispatches).       The approved proposal is a one-time token: dispatch moves it
      to `:executing` first (B-1583 — an atomic claim, so two concurrent
      dispatches of one approval cannot both run the action) and then
      `:executed`/`:failed`, so a replayed token or a second dispatch lands on
      a non-`:approved` proposal and is refused, and the B-227 idempotency key
      blocks any double side effect underneath.
    * AUDIT — reuses B-243 `executed_by_*` (stamped with the MCP API-key
      identity), B-227 idempotency, and `outcome`. The approval reference is the
      proposal itself (`approved_by_*` / `approval_reason`). Surfaced by the
      `AgentActionProposal :dispatches` read action + the `/dispatch-audit` view.

  No data layer: this resource exists only to host the generic MCP action, which
  delegates the real work to `OpsCenter.Agent.Executor.dispatch_approved/2`. Its
  own policy is `actor_present` on purpose — the ops-agent key is deliberately
  NON-admin (so it cannot reach the admin-gated reconciler tools directly), and
  the allow-list + approval token, not the caller's role, are the gate.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Executor
  alias OpsCenter.Agent.Policy
  alias OpsCenter.Domain.AgentActionProposal

  actions do
    action :dispatch, :map do
      description """
      Dispatch a human-approved, allow-listed operational action. The ONLY way to
      cause an ops_center mutation from the agent. Pass `proposal_id`, the id of an
      AgentActionProposal an operator has already approved. ops_center re-validates
      the approval (approved, human-bound, allow-listed, fresh, not yet consumed)
      and the allow-list SERVER-SIDE, then executes the bounded action and records
      the outcome. Reconciler-owned actions (version pins, pause/resume, ansible,
      ssh, fusebox) are impossible to reach here. Returns the dispatch outcome, or
      a refusal explaining why it was denied.
      """

      argument :proposal_id, :string do
        allow_nil? false

        description "Id of the human-approved AgentActionProposal to dispatch (the approval token)."
      end

      argument :expected_tool, :string do
        allow_nil? true

        description "Optional: the allow-listed tool name you expect this approval to carry (e.g. \"acknowledge_alert\"). If given and it does not match the approval, the dispatch is refused — a guard against dispatching the wrong approval."
      end

      argument :approval_token, :string do
        allow_nil? true

        description "RETIRED (B-1063): the token-based approval path is gone with the XMPP off-boarding. The argument is still accepted so a stale caller gets an explicit refusal rather than a confusing \"not approved\" error. A proposal must be approved by a human via `approve_action_proposal` (B-1570 — the coding-agent service /approvals surface; the old /agent LiveView is gone)."
      end

      run fn input, context ->
        do_dispatch(
          input.arguments.proposal_id,
          input.arguments[:expected_tool],
          input.arguments[:approval_token],
          context.actor
        )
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

  # --- dispatch flow --------------------------------------------------------

  defp do_dispatch(proposal_id, expected_tool, approval_token, actor) do
    with {:ok, proposal} <- load_proposal(proposal_id),
         {:ok, proposal} <- ensure_approved(proposal, approval_token),
         :continue <- approval_only(proposal, expected_tool),
         {:ok, proposal} <- validate_approval(proposal),
         :ok <- verify_expected_tool(proposal, expected_tool) do
      case Executor.dispatch_approved(proposal, actor) do
        {:ok, %{status: :executed} = done} ->
          {:ok, result(done, "dispatched")}

        {:ok, %{status: :failed} = done} ->
          {:error, tool_error("dispatch failed: #{done.outcome || "unknown error"}")}

        {:error, reason} ->
          {:error, tool_error("dispatch refused: #{inspect(reason)}")}
      end
    end
  end

  # An approved approval-only gate (Policy.approval_only_tools/0, e.g. a reboot
  # wave's) has nothing to run: the approval IS the action, and the workflow that
  # raised it reads it. Answer that plainly and change nothing; the proposal
  # stays :approved, which is what the wave checks.
  defp approval_only(%AgentActionProposal{status: :approved} = proposal, expected_tool) do
    cond do
      not Policy.approval_only?(proposal) ->
        :continue

      match?({:error, _}, verify_expected_tool(proposal, expected_tool)) ->
        verify_expected_tool(proposal, expected_tool)

      true ->
        {:ok,
         proposal
         |> result("approval_only")
         |> Map.put(
           "outcome",
           "#{proposal.tool_name} is an approval-only gate: there is nothing to dispatch. The " <>
             "approval is recorded and the workflow that raised it proceeds on its own" <>
             if(proposal.tool_name == "reboot_wave",
               do: " — the reboot wave now walks its hosts (watch /reboot-waves or reboot_wave_status).",
               else: "."
             )
         )}
    end
  end

  defp approval_only(_proposal, _expected_tool), do: :continue

  # Load the referenced proposal privileged (the ops-agent key cannot read the
  # admin-gated AgentActionProposal resource). The server-side gate runs after.
  defp load_proposal(proposal_id) do
    case Ash.get(AgentActionProposal, proposal_id, authorize?: false) do
      {:ok, proposal} ->
        {:ok, proposal}

      {:error, _} ->
        {:error, tool_error("no approved action found for approval id #{inspect(proposal_id)}")}
    end
  rescue
    _ -> {:error, tool_error("no approved action found for approval id #{inspect(proposal_id)}")}
  end

  # --- approval resolution ---------------------------------------------------
  #
  # B-1063: the XMPP approval bridge is GONE. A proposal now dispatches only if a
  # human already approved it (status :approved, via approve_action_proposal — B-1570). Everything else falls
  # through to `validate_approval/1`, which refuses it.
  #
  # This is a TIGHTENING, not a regression. The bridge let an HMAC token stand in
  # for a human approval, and the audit before its removal found it had never been
  # a working human path: 2 of 17 proposals ever approved (both 2026-07-10), 15
  # sitting `awaiting_approval`, and the only account with an `xmpp_jid` was the
  # `ops-agent` bot — no human could have approved over it.

  # Already human-approved (approve_action_proposal, B-1570) → dispatch.
  defp ensure_approved(%AgentActionProposal{status: :approved} = proposal, _token), do: {:ok, proposal}

  # A token supplied against an unapproved proposal is refused EXPLICITLY rather
  # than ignored. A stale caller still sending one must be told the path is gone,
  # not left to read a generic "not approved" and assume its token was rejected on
  # the merits.
  defp ensure_approved(%AgentActionProposal{status: :awaiting_approval} = proposal, token)
       when is_binary(token) and token != "" do
    {:error,
     tool_error(
       "approval #{proposal.id} is awaiting approval and the token-based approval path has been " <>
         "retired (B-1063, XMPP off-boarding); a human must approve it via approve_action_proposal (B-1570, surfaced in the coding-agent service /approvals page) before it can dispatch"
     )}
  end

  # Not approved, no token → untouched; validate_approval refuses it.
  defp ensure_approved(proposal, _token), do: {:ok, proposal}

  # THE server-side approval-token guard. Every clause is a refusal reason; only
  # a genuinely open, human-approved, allow-listed, fresh approval passes.
  defp validate_approval(%AgentActionProposal{} = proposal) do
    cond do
      proposal.status != :approved ->
        {:error,
         tool_error(
           "approval #{proposal.id} is #{proposal.status}, not an open :approved action " <>
             "(it is unapproved, rejected, stale, or already consumed)"
         )}

      # B-1611: a policy approval (a graduated tool) stands in for the human
      # only while the tool is STILL graduated under the current config.
      (is_nil(proposal.approved_by_user_id) or blank?(proposal.approval_reason)) and
          not AutoApprove.policy_approved?(proposal) ->
        {:error,
         tool_error("approval #{proposal.id} is not bound to a human approver (missing approved_by / approval_reason)")}

      not Policy.executable_proposal?(proposal) ->
        {:error,
         tool_error(
           "#{proposal.tool_name} is not on the dispatch allow-list " <>
             "(#{Enum.map_join(Policy.executable_tools(), ", ", &to_string/1)})"
         )}

      not Executor.executable?(proposal) ->
        {:error, tool_error("approval #{proposal.id} is stale (approved too long ago); re-approve to dispatch")}

      true ->
        {:ok, proposal}
    end
  end

  defp verify_expected_tool(_proposal, nil), do: :ok
  defp verify_expected_tool(%{tool_name: tool}, tool), do: :ok

  defp verify_expected_tool(%{tool_name: actual}, expected),
    do: {:error, tool_error("approval is for #{actual}, not #{expected}; refusing to dispatch a mismatched approval")}

  defp result(proposal, status) do
    %{
      "status" => status,
      "action" => proposal.tool_name,
      "proposal_id" => proposal.id,
      "approved_by" => proposal.approved_by_email,
      "approval_reason" => proposal.approval_reason,
      "executed_by" => proposal.executed_by_email,
      "idempotency_key" => proposal.idempotency_key,
      "outcome" => proposal.outcome,
      "proposal_status" => to_string(proposal.status)
    }
  end

  # Wrap a message as an InvalidArgument so AshAi renders it for MCP clients
  # (a plain-string error becomes an opaque "unexpected error occurred").
  defp tool_error(message) do
    Ash.Error.Action.InvalidArgument.exception(field: :proposal_id, message: message)
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_), do: false
end
