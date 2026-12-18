defmodule OpsCenter.Agent.Executor do
  @moduledoc """
  Guarded executor for approved agent action proposals.

  The executor dispatches a small allow-list of bounded actions after
  re-checking policy and approval freshness. It was deliberately
  non-infrastructure-mutating until B-1567 added `restart_host_unit`, the
  first action that touches a host — bounded at dispatch by
  `OpsCenter.Maintenance.Dispatcher` (recomputed plan, owed-unit and
  host-advertised checks, the fleet-wide maintenance lease, and a
  systemd-level verify), so the approval a human grants is for an action
  CLASS, never for a stale snapshot of the fleet.
  """

  alias OpsCenter.Agent.Deferrals
  alias OpsCenter.Agent.Memory
  alias OpsCenter.Agent.NoFixAck
  alias OpsCenter.Agent.Policy
  alias OpsCenter.Agent.StandingHumanAck
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.Maintenance.Dispatcher
  alias OpsCenter.Maintenance.ImageRebuild
  alias OpsCenter.Maintenance.VmRecycle

  require Ash.Query

  @max_approval_age_seconds 24 * 60 * 60
  @max_ack_minutes 30

  def execute(%AgentActionProposal{} = proposal, actor), do: run(proposal, actor, true)

  @doc """
  MCP dispatch entry for `dispatch_approved_action` (B-544 / OC-C).

  Identical guards to `execute/2`, but the resource side effects + the audit
  record run privileged (`authorize?: false`). The deterministic `Policy` gate
  plus the human approval already carried on the proposal ARE the authorization,
  so the (non-admin) ops-agent MCP key can trigger a bounded, allow-listed action
  without itself holding admin on Alert / LogFinding / AgentActionProposal — which
  is what keeps every reconciler-owned mutation out of the agent's reach.

  `actor` is the MCP API-key identity and is recorded as `executed_by` for audit.
  """
  def dispatch_approved(%AgentActionProposal{} = proposal, actor), do: run(proposal, actor, false)

  defp run(%AgentActionProposal{} = proposal, actor, authorize?) do
    proposal = reload(proposal, actor, authorize?)
    key = idempotency_key(proposal)

    cond do
      proposal.status in [:executed, :failed] and proposal.idempotency_key == key ->
        {:ok, proposal}

      proposal.status in [:executed, :failed] ->
        {:error, :already_executed}

      # B-1583: another dispatch claimed this proposal and is running it right
      # now. Refuse without touching the record — the in-flight dispatch owns
      # the outcome write.
      proposal.status == :executing ->
        {:error, :dispatch_in_progress}

      not Policy.executable_proposal?(proposal) ->
        mark_failed(
          proposal,
          key,
          "proposal is not approved for low-risk execution",
          actor,
          authorize?
        )

      stale?(proposal) ->
        mark_failed(proposal, key, "proposal approval is stale", actor, authorize?)

      true ->
        case claim_dispatch(proposal, actor, authorize?) do
          {:ok, claimed} -> dispatch(claimed, key, actor, authorize?)
          :error -> {:error, :dispatch_in_progress}
        end
    end
  end

  # B-1583: the atomic claim that closes the check-then-act race between the
  # status read above and the action below. One UPDATE ... WHERE status =
  # 'approved' — two concurrent dispatches cannot both flip it; the loser
  # matches zero rows and is refused as :dispatch_in_progress.
  defp claim_dispatch(proposal, actor, authorize?) do
    AgentActionProposal
    |> Ash.Query.filter(id == ^proposal.id and status == :approved)
    |> Ash.bulk_update(:claim_dispatch, %{},
      actor: actor,
      authorize?: authorize?,
      return_records?: true
    )
    |> case do
      %Ash.BulkResult{status: :success, records: [claimed]} -> {:ok, claimed}
      _ -> :error
    end
  end

  def mark_outcome_feedback(%AgentActionProposal{} = proposal, feedback, actor) when feedback in [:good, :bad] do
    with {:ok, updated} <-
           AgentActionProposal.mark_outcome_feedback(proposal, feedback, actor: actor) do
      _ = remember_feedback(updated)
      {:ok, updated}
    end
  end

  def executable?(%AgentActionProposal{} = proposal), do: Policy.executable_proposal?(proposal) and not stale?(proposal)

  def idempotency_key(%AgentActionProposal{} = proposal) do
    "agent-action-proposal:#{proposal.id}:#{proposal.tool_name}"
  end

  defp dispatch(%{tool_name: "acknowledge_alert"} = proposal, key, actor, authorize?) do
    with {:ok, alert} <- fetch_alert(proposal, actor, authorize?),
         {:ok, acknowledged_until} <- ack_until(proposal),
         {:ok, acked} <-
           Alert.acknowledge(alert, acknowledged_until, %{ack_reason: ack_reason(proposal)},
             actor: actor,
             authorize?: authorize?
           ) do
      # B-3224: after two agent re-acks, file ONE human finding instead of
      # letting the third ack hide the problem again.
      Deferrals.escalate_if_looping(acked)

      mark_executed(
        proposal,
        key,
        "acknowledged alert #{alert.id} until #{DateTime.to_iso8601(acknowledged_until)}",
        actor,
        authorize?
      )
    else
      {:error, reason} -> mark_failed(proposal, key, inspect(reason), actor, authorize?)
      error -> mark_failed(proposal, key, inspect(error), actor, authorize?)
    end
  end

  defp dispatch(%{tool_name: "extend_alert_ack"} = proposal, key, actor, authorize?) do
    with {:ok, alert} <- fetch_alert(proposal, actor, authorize?),
         {:ok, acknowledged_until} <- ack_until(proposal),
         {:ok, _alert} <-
           Alert.extend_ack(alert, acknowledged_until, %{ack_reason: ack_reason(proposal)},
             actor: actor,
             authorize?: authorize?
           ) do
      mark_executed(
        proposal,
        key,
        "extended alert #{alert.id} acknowledgement until #{DateTime.to_iso8601(acknowledged_until)}",
        actor,
        authorize?
      )
    else
      {:error, reason} -> mark_failed(proposal, key, inspect(reason), actor, authorize?)
      error -> mark_failed(proposal, key, inspect(error), actor, authorize?)
    end
  end

  # B-1567 (B-1539 slice 2): the first infrastructure-mutating dispatch. The
  # proposal spine carries the human approval; Maintenance.Dispatcher owns the
  # fences (recomputed plan, owed unit, host-advertised allow-list, fleet
  # lease, systemd-verified outcome) and refuses rather than guesses.
  defp dispatch(%{tool_name: "restart_host_unit"} = proposal, key, actor, authorize?) do
    with {:ok, server} <- required_arg(proposal, "server"),
         {:ok, unit} <- required_arg(proposal, "unit"),
         {:ok, outcome} <-
           Dispatcher.restart_unit(server, unit,
             holder: "proposal:#{proposal.id}",
             incident: incident_link(proposal.tool_args)
           ) do
      mark_executed(proposal, key, outcome, actor, authorize?)
    else
      {:error, reason} ->
        mark_failed(
          proposal,
          key,
          "restart_host_unit refused: #{inspect(reason)}",
          actor,
          authorize?
        )
    end
  end

  # B-3220: a declared, running-but-wedged host unit is restarted through its
  # OWN fence (ManagedService policy), not by widening restart_host_unit's
  # "owed by needrestart" fence. Human approval still rides on the proposal.
  defp dispatch(%{tool_name: "restart_managed_unit"} = proposal, key, actor, authorize?) do
    with {:ok, server} <- required_arg(proposal, "server"),
         {:ok, unit} <- required_arg(proposal, "unit"),
         {:ok, outcome} <-
           Dispatcher.restart_managed_unit(server, unit,
             holder: "proposal:#{proposal.id}",
             incident: incident_link(proposal.tool_args)
           ) do
      mark_executed(proposal, key, outcome, actor, authorize?)
    else
      {:error, reason} ->
        mark_failed(
          proposal,
          key,
          "restart_managed_unit refused: #{inspect(reason)}",
          actor,
          authorize?
        )
    end
  end

  # B-1571 (B-1539 slice 3): a bounded package update. The proposal carries an
  # EXPLICIT package list (`packages: ["name" | "name=version", ...]`) — there
  # is no blanket-upgrade path. `dry_run: true` runs the apt simulation only
  # (the ticket's shadow-first requirement) and never takes the lease.
  defp dispatch(%{tool_name: "apply_host_updates"} = proposal, key, actor, authorize?) do
    with {:ok, server} <- required_arg(proposal, "server"),
         {:ok, packages} <- required_arg(proposal, "packages"),
         {:ok, outcome} <-
           Dispatcher.apply_updates(server, packages,
             dry_run: proposal.tool_args["dry_run"] == true,
             holder: "proposal:#{proposal.id}"
           ) do
      if proposal.tool_args["dry_run"] != true, do: recheck_host_alerts()
      mark_executed(proposal, key, outcome, actor, authorize?)
    else
      {:error, reason} ->
        mark_failed(
          proposal,
          key,
          "apply_host_updates refused: #{inspect(reason)}",
          actor,
          authorize?
        )
    end
  end

  # B-1539 slice 4: the reboot rung, shadow first — only a dry run acts (the
  # Dispatcher recomputes the plan and checks every precondition); a live
  # reboot is refused until the fusebox primitive exists (slice 4b).
  defp dispatch(%{tool_name: "reboot_host"} = proposal, key, actor, authorize?) do
    args = proposal.tool_args || %{}

    with {:ok, server} <- required_arg(proposal, "server"),
         {:ok, outcome} <-
           Dispatcher.reboot_host(server,
             dry_run: args["dry_run"] == true,
             holder: "proposal:#{proposal.id}",
             accept_downtime: List.wrap(args["accept_downtime"]),
             prerequisites_attested: args["prerequisites_attested"] == true
           ) do
      mark_executed(proposal, key, outcome, actor, authorize?)
    else
      {:error, reason} ->
        mark_failed(proposal, key, "reboot_host refused: #{inspect(reason)}", actor, authorize?)
    end
  end

  # B-1599: rebuild the guest image of a project's DEPLOYED commit (never a new
  # one). ImageRebuild owns the fences and refuses rather than guesses; the
  # reconciler performs the swap once the new artifact is ready.
  defp dispatch(%{tool_name: "rebuild_guest_image"} = proposal, key, actor, authorize?) do
    with {:ok, project} <- required_arg(proposal, "project"),
         {:ok, outcome} <- ImageRebuild.rebuild(project) do
      mark_executed(proposal, key, outcome, actor, authorize?)
    else
      {:error, reason} ->
        mark_failed(
          proposal,
          key,
          "rebuild_guest_image refused: #{inspect(reason)}",
          actor,
          authorize?
        )
    end
  end

  # B-1609: recycle one VM. VmRecycle owns the fences (paused, swap in flight,
  # ambiguous placement, no healthy peer, cooldown) and refuses rather than
  # guesses; the reconciler recreates the VM at desired_version.
  defp dispatch(%{tool_name: "recycle_vm"} = proposal, key, actor, authorize?) do
    with {:ok, project} <- required_arg(proposal, "project"),
         {:ok, server} <- required_arg(proposal, "server"),
         {:ok, outcome} <- VmRecycle.recycle(project, server) do
      mark_executed(proposal, key, outcome, actor, authorize?)
    else
      {:error, reason} ->
        mark_failed(proposal, key, "recycle_vm refused: #{inspect(reason)}", actor, authorize?)
    end
  end

  defp dispatch(%{tool_name: "attach_log_finding_diagnosis"} = proposal, key, actor, authorize?) do
    with {:ok, finding} <- fetch_log_finding(proposal, actor, authorize?),
         {:ok, context} <- log_finding_context(finding, proposal),
         {:ok, _finding} <-
           LogFinding.update(finding, %{agent_context: context},
             actor: actor,
             authorize?: authorize?
           ) do
      mark_executed(
        proposal,
        key,
        "attached diagnosis to log finding #{finding.id}",
        actor,
        authorize?
      )
    else
      {:error, reason} -> mark_failed(proposal, key, inspect(reason), actor, authorize?)
      error -> mark_failed(proposal, key, inspect(error), actor, authorize?)
    end
  end

  defp dispatch(proposal, key, actor, authorize?) do
    mark_failed(
      proposal,
      key,
      "executor has no handler for #{proposal.tool_name}",
      actor,
      authorize?
    )
  end

  # A real apply just changed the host: clear its host_vulnerable alerts now
  # rather than at the next daily scan (HostVulnerableRecheck). Delayed so a
  # facts-reporting host has posted its new inventory. Best-effort — a failed
  # enqueue must not fail the executed action.
  defp recheck_host_alerts do
    %{}
    |> OpsCenter.Jobs.HostVulnerableRecheck.new(schedule_in: 180)
    |> Oban.insert()

    :ok
  rescue
    _ -> :ok
  end

  defp mark_executed(proposal, key, outcome, actor, authorize?) do
    with {:ok, updated} <-
           AgentActionProposal.mark_executed(proposal, key, outcome,
             actor: actor,
             authorize?: authorize?
           ) do
      _ = remember_outcome(updated, :executed)
      {:ok, updated}
    end
  end

  defp mark_failed(proposal, key, outcome, actor, authorize?) do
    with {:ok, updated} <-
           AgentActionProposal.mark_failed(proposal, key, outcome,
             actor: actor,
             authorize?: authorize?
           ) do
      _ = remember_outcome(updated, :failed)
      {:ok, updated}
    end
  end

  defp reload(proposal, actor, authorize?) do
    case AgentActionProposal.get(proposal.id, actor: actor, authorize?: authorize?) do
      {:ok, fresh} -> fresh
      _ -> proposal
    end
  end

  defp stale?(%{approved_at: nil}), do: true

  defp stale?(%{approved_at: approved_at}) do
    DateTime.diff(DateTime.utc_now(), approved_at, :second) >= @max_approval_age_seconds
  end

  defp fetch_alert(%{tool_args: args}, actor, authorize?) do
    case get_arg(args, "alert_id") do
      nil -> {:error, :missing_alert_id}
      alert_id -> Alert.get(alert_id, actor: actor, authorize?: authorize?)
    end
  end

  defp fetch_log_finding(%{tool_args: args}, actor, authorize?) do
    case get_arg(args, "finding_id") do
      nil -> {:error, :missing_finding_id}
      finding_id -> LogFinding.get(finding_id, actor: actor, authorize?: authorize?)
    end
  end

  # What each dispatch clause below reads before it acts. ActionProposalCreate
  # checks these at AUTHORING time (2026-10-03): until then a proposal missing
  # one was approved by a human (or by policy) and only failed at dispatch —
  # 3 of 6 agent proposals between 2026-10-01 and 10-03 (`host` for `server`,
  # no `packages`, no `finding_id`; B-1683).
  @required_args %{
    "acknowledge_alert" => ["alert_id"],
    "extend_alert_ack" => ["alert_id"],
    "restart_host_unit" => ["server", "unit"],
    "restart_managed_unit" => ["server", "unit"],
    "apply_host_updates" => ["server", "packages"],
    "reboot_host" => ["server"],
    "rebuild_guest_image" => ["project"],
    "recycle_vm" => ["project", "server"],
    "attach_log_finding_diagnosis" => ["finding_id"]
  }

  @doc "The `tool_args` keys dispatching `tool_name` requires (`[]` for unknown tools)."
  @spec required_args(String.t()) :: [String.t()]
  def required_args(tool_name), do: Map.get(@required_args, tool_name, [])

  defp required_arg(%{tool_args: args}, key) do
    case get_arg(args, key) do
      nil -> {:error, missing_arg_error(key)}
      "" -> {:error, missing_arg_error(key)}
      value -> {:ok, value}
    end
  end

  # Every call site passes a compile-time literal; keep it that way rather than
  # building atoms from a parameter.
  defp missing_arg_error("server"), do: :missing_server
  defp missing_arg_error("unit"), do: :missing_unit
  defp missing_arg_error("packages"), do: :missing_packages
  defp missing_arg_error("project"), do: :missing_project

  # B-1538: an acknowledgement records WHY. The agent already stated its reasoning
  # on the proposal, and a human already approved that reasoning — so the ack
  # carries it onto the alert instead of leaving a silent mute whose only
  # explanation lives in a proposal row nobody will think to look up.
  defp ack_reason(proposal) do
    ["agent proposal #{proposal.id}", proposal.diagnosis, proposal.approval_reason]
    |> Enum.reject(&blank?/1)
    |> Enum.join(" — ")
  end

  defp ack_until(%{tool_name: tool_name, tool_args: args}) do
    # A no-fix dependency ack (NoFixAck) or a standing human-only ack
    # (StandingHumanAck) may last up to a week; every other agent
    # acknowledgement keeps the 30-minute cap.
    max =
      cond do
        NoFixAck.eligible?(tool_name, args) -> NoFixAck.max_minutes()
        StandingHumanAck.eligible?(tool_name, args) -> StandingHumanAck.max_minutes()
        true -> @max_ack_minutes
      end

    minutes =
      args
      |> get_arg("minutes", @max_ack_minutes)
      |> normalize_minutes()

    if minutes in 1..max do
      {:ok, DateTime.shift(DateTime.utc_now(), minute: minutes)}
    else
      {:error, :ack_duration_out_of_bounds}
    end
  end

  defp log_finding_context(finding, proposal) do
    marker = "Agent proposal #{proposal.id}"
    existing = finding.agent_context || ""

    if String.contains?(existing, marker) do
      {:ok, existing}
    else
      {:ok,
       [existing, diagnosis_block(marker, proposal)]
       |> Enum.reject(&blank?/1)
       |> Enum.join("\n\n")}
    end
  end

  defp diagnosis_block(marker, proposal) do
    String.trim("""
    #{marker}
    Diagnosis: #{proposal.diagnosis || "not provided"}
    Proposed action: #{proposal.proposed_action}
    Approval reason: #{proposal.approval_reason || "not recorded"}
    """)
  end

  defp remember_outcome(proposal, status) do
    Memory.remember_once(outcome_memory_content(proposal, status),
      source_id: "agent_action_proposal:#{proposal.id}:#{status}",
      entry_type: "outcome",
      source: "system",
      summary: "Agent proposal #{proposal.tool_name} #{status}",
      tags: ["outcome", "agent-proposal", "tool:#{proposal.tool_name}", "status:#{status}"],
      metadata: %{
        "source_type" => "agent_action_proposal",
        "source_id" => proposal.id,
        "tool_name" => proposal.tool_name,
        "status" => to_string(status),
        "risk_level" => to_string(proposal.risk_level),
        "scope_key" => proposal.scope_key,
        "source_link" => "/agent",
        "tags" => ["outcome", "agent-proposal", "tool:#{proposal.tool_name}"]
      },
      confidence: 0.8,
      half_life_days: 90.0
    )
  end

  defp remember_feedback(%{outcome_feedback: nil}), do: :ok

  defp remember_feedback(proposal) do
    Memory.remember_once(
      "Operator marked agent proposal #{proposal.id} outcome as #{proposal.outcome_feedback}.",
      source_id: "agent_action_proposal:#{proposal.id}:feedback:#{proposal.outcome_feedback}",
      entry_type: "outcome",
      source: "operator",
      summary: "Agent proposal outcome marked #{proposal.outcome_feedback}",
      tags: ["outcome", "agent-proposal", "feedback:#{proposal.outcome_feedback}"],
      metadata: %{
        "source_type" => "agent_action_proposal_feedback",
        "source_id" => proposal.id,
        "feedback" => to_string(proposal.outcome_feedback),
        "source_link" => "/agent"
      },
      confidence: 0.9,
      half_life_days: 180.0
    )
  end

  defp outcome_memory_content(proposal, status) do
    String.trim("""
    Agent action proposal outcome.

    Proposal: #{proposal.id}
    Tool: #{proposal.tool_name}
    Status: #{status}
    Scope: #{proposal.scope_key || "platform"}
    Proposed action: #{proposal.proposed_action}
    Approval reason: #{proposal.approval_reason || "not recorded"}
    Outcome: #{proposal.outcome || "not recorded"}
    """)
  end

  defp get_arg(args, key, default \\ nil)

  defp get_arg(args, key, default) when is_map(args),
    do: Map.get(args, key) || Map.get(args, atom_arg_key(key)) || default

  defp get_arg(_args, _key, default), do: default

  defp atom_arg_key("alert_id"), do: :alert_id
  defp atom_arg_key("finding_id"), do: :finding_id
  defp atom_arg_key("minutes"), do: :minutes
  defp atom_arg_key("server"), do: :server
  defp atom_arg_key("unit"), do: :unit
  defp atom_arg_key(_key), do: nil

  defp normalize_minutes(minutes) when is_integer(minutes), do: minutes

  defp normalize_minutes(minutes) when is_binary(minutes) do
    case Integer.parse(minutes) do
      {parsed, ""} -> parsed
      _ -> :invalid
    end
  end

  defp normalize_minutes(_minutes), do: :invalid

  defp blank?(value), do: is_nil(value) or String.trim(value) == ""

  # B-2556: `reason: "incident"` restarts a unit needrestart does not owe, on
  # the strength of a linked situation or alert the dispatcher re-checks. Any
  # other proposal takes the owed path (nil).
  defp incident_link(%{"reason" => "incident"} = args), do: Map.take(args, ["situation_id", "alert_id"])

  defp incident_link(_), do: nil
end
