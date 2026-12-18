defmodule OpsCenter.Maintenance.UnitRestartCampaign do
  @moduledoc """
  B-1816: raise the `restart_units` rung, the way `RebootCampaign` raises
  `reboot_host`.

  After a library upgrade most hosts owe a unit restart, not a reboot — the
  planner already says so (`rung: restart_units`, `actionable: true`) and
  `Maintenance.Dispatcher.restart_unit/2` has executed an approved
  `restart_host_unit` end to end since B-1567. But nothing RAISED those
  proposals: `RebootCampaign` only picks plans with a `reboot_host` step, and
  the coding-agent service raises only `recycle_vm`. a compute host's two site tunnels owed a
  restart from 2026-10-08 with the alert saying "schedule a drain and bounce".

  ## One step per tick (cron, every 10 min)

    1. A campaign proposal is open:
         * `:approved` → dispatch it (the Dispatcher recomputes the plan, takes
           the fleet lease, restarts, verifies against systemd);
         * `:awaiting_approval` / `:executing` → wait.
    2. Otherwise take the first host in `Planner.fleet_plan/2` order (blocked
       hosts excluded, cheapest rung first) whose plan carries a
       `restart_units` step, ask that host which units it will drive
       (`Fusebox.Systemd.allowed_services/0`, never mirrored), and raise ONE
       `restart_host_unit` proposal for the first owed unit it advertises.
    3. Owed units the host will NOT drive (patroni by name, B-2525; anything with no
       sudoers grant) cannot be reached by this path at all: they are filed as
       one finding per host, deduped on the unit set, so a human sees them
       instead of the alert sitting open.

  One unit per proposal and one open proposal fleet-wide: the dispatcher's
  lease is the hard bound, this keeps the approval queue to one card.

  Approval stays where `AutoApprove` puts it: guarded (a human approves) until
  `restart_host_unit` is listed in `AGENT_AUTO_APPROVE_TOOLS`.

  ## Modes

  `config :ops_center, :unit_restart_campaign, mode: …` (env
  `UNIT_RESTART_CAMPAIGN_MODE`): `:off` (default) or `:propose`.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 300, states: [:available, :scheduled, :executing]]

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Executor
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.MaintenancePlan
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Maintenance.Planner
  alias OpsCenter.Topology

  require Ash.Query
  require Logger

  @trigger_type "maintenance"
  @prefix "unit-restart/"
  @tool "restart_host_unit"
  @lookback_s 2 * 24 * 3600

  @impl Oban.Worker
  def perform(_job) do
    result = tick(DateTime.utc_now())
    Logger.info("UnitRestartCampaign (#{mode()}): #{inspect(result)}")
    :ok
  end

  @spec mode() :: :off | :propose
  def mode do
    case config()[:mode] do
      m when m in [:propose, "propose"] -> :propose
      _ -> :off
    end
  end

  @doc "One campaign step (see moduledoc). Returns what it did or why it waited."
  @spec tick(DateTime.t()) :: term()
  def tick(now) do
    if mode() == :off, do: :off, else: step(now)
  end

  # Any open restart_host_unit counts, whoever authored it: the SRE agent raises
  # its own (2026-10-09: two a compute host tunnel cards from the ops lane), and a
  # second card for the same restart is noise on /approvals. Only OUR approved
  # proposals are dispatched here — an agent dispatches its own.
  defp step(now) do
    open =
      Enum.filter(
        open_proposals(now),
        &(&1.status in [:awaiting_approval, :approved, :executing])
      )

    case Enum.find(open, &(ours?(&1) and &1.status == :approved)) || List.first(open) do
      %{status: :approved} = p ->
        if ours?(p),
          do: {:dispatched, unit_of(p), p.id, dispatch(p)},
          else: {:approved, unit_of(p), p.id}

      %{status: status} = p ->
        {status, unit_of(p), p.id}

      nil ->
        maybe_start(now)
    end
  end

  defp maybe_start(now) do
    {hosts, fleet} = observe()

    case hosts |> Planner.fleet_plan(fleet) |> candidates() do
      [] -> :nothing_owed
      [plan | _] -> start_host(plan, now)
    end
  end

  @doc """
  Plans the campaign may raise, in fleet order (pure): actionable, with a
  `restart_units` step naming at least one unit.
  """
  def candidates(%{"plans" => plans}) do
    Enum.filter(plans, &(&1["actionable"] == true and owed_units(&1) != []))
  end

  def candidates(_), do: []

  @doc "The units a plan's `restart_units` step owes (pure)."
  def owed_units(plan) do
    (plan["steps"] || [])
    |> Enum.find(&(&1["action"] == "restart_units"))
    |> case do
      nil -> []
      step -> step["units"] || []
    end
  end

  @doc """
  Split owed units into those the host advertises and those it will not drive
  (pure). Matches the Dispatcher: `foo.service` is advertised as `foo`.
  """
  def split_advertised(units, advertised) do
    # B-2525: patroni is never drivable here, even when the host advertises it
    # (its sudoers grant exists for the PatroniMember converger). It falls into
    # the human-facing "unreachable" finding instead.
    never = OpsCenter.Maintenance.Dispatcher.never_restart()

    Enum.split_with(units, fn unit ->
      base = base_name(unit)
      base in advertised and base not in never
    end)
  end

  defp start_host(plan, now) do
    server = plan["server"]

    case rpc(server, Fusebox.Systemd, :allowed_services, []) do
      advertised when is_list(advertised) ->
        {drivable, unreachable} = split_advertised(owed_units(plan), advertised)
        finding = if unreachable != [], do: file_unreachable(server, unreachable, plan)

        case drivable do
          [unit | _] -> {:proposed, server, unit, author!(server, unit, plan, now), finding}
          [] -> {:no_drivable_unit, server, unreachable, finding}
        end

      other ->
        {:allow_list_unreadable, server, other}
    end
  end

  defp author!(server, unit, plan, now) do
    trigger_id = "#{@prefix}#{server}/#{unit}/#{Date.to_iso8601(DateTime.to_date(now))}"

    {:ok, proposal} =
      Proposals.author(
        %{
          trigger_type: @trigger_type,
          trigger_id: trigger_id,
          scope_key: "server:#{server}",
          proposed_action:
            "Restart #{unit} on #{server}: it still maps superseded libraries " <>
              "(needrestart). A unit restart, not a reboot.",
          diagnosis:
            "#{plan["why"]}\n\nRaised by UnitRestartCampaign (B-1816). At dispatch the plan " <>
              "is recomputed, the unit must still be owed and advertised by the host, the " <>
              "fleet-wide maintenance lease must be free, and `systemctl is-active` is " <>
              "asked directly afterwards.",
          tool_name: @tool,
          tool_args: %{"server" => server, "unit" => unit},
          memory_refs: []
        },
        nil
      )

    proposal |> AutoApprove.apply() |> Map.get(:id)
  end

  @doc """
  The `file_agent_finding` arguments for units a host owes a restart but will
  not let the control plane drive (pure).
  """
  def unreachable_finding(server, units, plan) do
    units = Enum.sort(units)

    %{
      trigger_type: @trigger_type,
      trigger_id: "#{@prefix}#{server}/unreachable/#{Enum.join(units, ",")}",
      title: "#{server} owes a restart of #{Enum.join(units, ", ")} that no agent path can perform",
      summary:
        "#{plan["why"]} The planner owes a `restart_units` step for " <>
          "#{Enum.join(units, ", ")}, but #{server}'s fusebox does not advertise " <>
          if(length(units) == 1, do: "it", else: "them") <>
          " (Fusebox.Systemd.allowed_services/0 = its candidate list ∩ what sudo " <>
          "permits). The host_updates_pending alert stays open until a human restarts " <>
          "them.",
      recommended_action:
        "Restart by hand on #{server} (`systemctl restart #{Enum.join(units, " ")}`), or, " <>
          "if the unit is safe to bounce routinely, add it to fusebox's candidate list and " <>
          "an explicit sudoers grant (never a glob) so UnitRestartCampaign can raise it. " <>
          "patroni.service stays human by design.",
      severity: "warning",
      runbook: "host-updates-pending.md"
    }
  end

  defp file_unreachable(server, units, plan) do
    OpsCenter.Domain.AgentFindingFile
    |> Ash.ActionInput.for_action(:file, unreachable_finding(server, units, plan))
    |> Ash.run_action(authorize?: false)
    |> case do
      {:ok, %{"number" => number}} -> {:finding, number}
      other -> {:finding_failed, other}
    end
  rescue
    e -> {:finding_failed, Exception.message(e)}
  end

  defp dispatch(proposal) do
    case Executor.dispatch_approved(proposal, nil) do
      {:ok, updated} -> {updated.status, updated.outcome}
      other -> other
    end
  end

  defp open_proposals(now) do
    since = DateTime.shift(now, second: -@lookback_s)

    AgentActionProposal
    |> Ash.Query.filter(tool_name == @tool and inserted_at > ^since)
    |> Ash.read!(authorize?: false)
  end

  defp ours?(p), do: p.trigger_type == @trigger_type and String.starts_with?(p.trigger_id || "", @prefix)

  defp unit_of(p), do: "#{(p.tool_args || %{})["unit"]}@#{(p.tool_args || %{})["server"]}"

  defp base_name(unit), do: String.replace_suffix(unit, ".service", "")

  # --- seams (shared with Maintenance.Dispatcher's test overrides) -----------

  defp observe do
    (Application.get_env(:ops_center, :maintenance_observe_override) ||
       (&MaintenancePlan.observe/0)).()
  end

  defp rpc(server, module, function, args) do
    fun =
      Application.get_env(:ops_center, :maintenance_fusebox_rpc_override) ||
        (&FirecrackerManager.fusebox_rpc/5)

    fun.(Topology.fusebox_node(server), module, function, args, 30_000)
  end

  defp config, do: Application.get_env(:ops_center, :unit_restart_campaign, [])
end
