defmodule OpsCenter.Maintenance.RebootCampaign do
  @moduledoc """
  Rolling kernel reboots, raised by the system instead of a human (2026-10-03).

  Every kernel update leaves `host_updates_pending` on every host until it is
  rebooted, and every reboot is the same five-step procedure (B-1539). The
  pieces all existed — `Planner` orders the fleet and states every precondition,
  `Dispatcher.reboot_host/2` re-checks them at dispatch and holds the fleet
  lease through boot and `RebootVerify` — but nothing RAISED the proposals, so
  a human drove each host by hand (2026-09-30: every host in one sitting).

  ## One step per tick

  Every tick (cron, every 10 min) does at most one thing, in this order:

    1. A campaign reboot proposal is open:
         * `:awaiting_approval` → wait for the human (or policy) decision;
         * `:approved` → dispatch it — immediately in `:propose` mode (the
           approver chose the moment), only inside `window_utc` in
           `:authoritative` mode;
         * `:executing` → wait.
    2. A campaign reboot executed within `@settle_s` → wait. `RebootVerify`
       holds the fleet lease until the host proves it is back; the settle time
       keeps the next host from starting before the plan sees the fresh facts.
    3. Otherwise pick the NEXT host from `Planner.fleet_plan/2` (its order:
       blocked hosts excluded, Patroni leader last, compute hosts serialised)
       whose plan carries a `reboot_host` step, and raise it:
         * the pre-reboot check (below) must pass;
         * a dry-run `reboot_host` (approved by construction — it reboots
           nothing) is dispatched at once: the Dispatcher recomputes the plan and
           runs every precondition;
         * only if that dry run EXECUTED, the real `reboot_host` proposal is
           authored with the plan's single-homed projects in `accept_downtime`
           and the attestation evidence in its diagnosis.

  ## What it will not do

    * **The Patroni leader.** The planner marks the switchover
      `agent_may_perform: false` ("Patroni is single-writer by design"); a
      leader host is reported (`{:leader_needs_switchover, server}`) and left
      for a human. The planner orders it last, so it is one command at the end
      of a cycle.
    * **Any other human prerequisite** (a pending conffile review). Reported,
      skipped.
    * **Two hosts at once.** One open proposal at a time; the fleet lease and
      `RebootVerify` are the hard bound.

  ## The nftables prerequisite, checked instead of attested

  The runbook's step 1 exists because a boot-time nftables load failure left
  a compute host with no firewall or NAT (2026-09-03). The campaign does not apply
  Ansible (forbidden to agents); it PROVES the on-disk ruleset will load:
  `Fusebox.HostPrecheck.nftables/0` (`nft -c -f /etc/nftables.conf` through an
  exact-argv sudo grant), and no active `host_config_drift` /
  `host_file_integrity_drift` alert on the host (the ruleset is the baselined
  one). Both pass → `prerequisites_attested: true`, with the evidence written
  into the proposal. Either fails → nothing is proposed.

  ## Modes

  `config :ops_center, :reboot_campaign, mode: …, window_utc: {start_h, end_h}`
  (env `REBOOT_CAMPAIGN_MODE`):

    * `:off` (default) — nothing.
    * `:propose` — raises dry run + real proposal; a human approves on
      /approvals; dispatched on the next tick.
    * `:authoritative` — the same, but only starts and dispatches inside the
      window. Whether the real reboot is approved by policy is still B-1611's
      call (`reboot_host` listed in `AGENT_AUTO_APPROVE_TOOLS`), and it only
      actually reboots with `REBOOT_RUNG_MODE=authoritative`.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 300, states: [:available, :scheduled, :executing]]

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Executor
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.MaintenancePlan
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Maintenance.Planner
  alias OpsCenter.Topology

  require Ash.Query
  require Logger

  @trigger_type "maintenance"
  @prefix "reboot-campaign/"
  @settle_s 45 * 60
  @lookback_s 3 * 24 * 3600
  @drift_alerts [:host_config_drift, :host_file_integrity_drift]
  @attestable_prereqs ["apply_nftables_role"]

  @impl Oban.Worker
  def perform(_job) do
    result = tick(DateTime.utc_now())
    Logger.info("RebootCampaign (#{mode()}): #{inspect(result)}")
    :ok
  end

  @spec mode() :: :off | :propose | :authoritative
  def mode do
    case config()[:mode] do
      m when m in [:propose, :authoritative] -> m
      m when m in ["propose", "authoritative"] -> String.to_existing_atom(m)
      _ -> :off
    end
  end

  @doc "The window real reboots may start/dispatch in (`:authoritative`), UTC hours."
  def window_utc, do: config()[:window_utc] || {14, 17}

  @doc "One campaign step (see moduledoc). Returns what it did or why it waited."
  @spec tick(DateTime.t()) :: term()
  def tick(now) do
    cond do
      mode() == :off -> :off
      # B-3042: a reboot wave is the one driver while it runs; two schedulers
      # raising reboot proposals for the same hosts is the interleave the
      # wave's single active slot exists to prevent.
      OpsCenter.Maintenance.RebootWave.active?() -> :wave_active
      true -> step(now)
    end
  end

  defp step(now) do
    props = campaign_proposals(now)

    case Enum.find(
           props,
           &(not dry_run?(&1) and &1.status in [:awaiting_approval, :approved, :executing])
         ) do
      %{status: :awaiting_approval} = p ->
        {:waiting_for_approval, server_of(p), p.id}

      %{status: :executing} = p ->
        {:executing, server_of(p), p.id}

      %{status: :approved} = p ->
        if mode() == :authoritative and not in_window?(now),
          do: {:outside_window, server_of(p), p.id},
          else: {:dispatched, server_of(p), p.id, dispatch(p)}

      nil ->
        maybe_start(now, props)
    end
  end

  defp maybe_start(now, props) do
    cond do
      mode() == :authoritative and not in_window?(now) ->
        :outside_window

      settling?(props, now) ->
        :settling_after_reboot

      true ->
        {hosts, fleet} = observe()
        fleet_plan = Planner.fleet_plan(hosts, fleet)

        case candidates(fleet_plan) do
          [] -> fleet_plan |> pick() |> surface(fleet_plan)
          plans -> start_first(plans, now)
        end
    end
  end

  @doc """
  The next host to reboot from a `Planner.fleet_plan/2` result (pure):
  `{:ok, plan}`, `{:leader_needs_switchover, server}`,
  `{:needs_human, server, prereqs}` or `:nothing_to_reboot`.
  """
  def pick(%{"plans" => plans}) do
    rebootable = Enum.filter(plans, &reboot_step?/1)

    case Enum.find(rebootable, &(unattestable_prereqs(&1) == [])) do
      %{} = plan ->
        {:ok, plan}

      nil ->
        case rebootable do
          [] ->
            :nothing_to_reboot

          [first | _] ->
            if "patroni_switchover" in unattestable_prereqs(first),
              do: {:leader_needs_switchover, first["server"]},
              else: {:needs_human, first["server"], unattestable_prereqs(first)}
        end
    end
  end

  def pick(_), do: :nothing_to_reboot

  @doc """
  Every host the campaign may raise, in fleet order (pure): a `reboot_host`
  step and no prerequisite it cannot check itself.
  """
  # A host without fusebox is never a candidate: its nftables attestation is an
  # RPC to a node that does not exist, which every campaign tick retried
  # (`:nodedown` every 10 min on the db voter, B-1802).
  def candidates(%{"plans" => plans}) do
    Enum.filter(
      plans,
      &(reboot_step?(&1) and unattestable_prereqs(&1) == [] and not no_fusebox?(&1))
    )
  end

  def candidates(_), do: []

  # Try the candidates in order and raise the FIRST one that passes its checks.
  # A host that cannot be raised (the db voter runs no fusebox, so its nftables
  # check is `:nodedown`; a failed dry run) is skipped, not a wall: on
  # 2026-10-03 the first tick stopped at the db voter and would have stalled the
  # campaign there forever. The skips are reported so a human sees them.
  defp start_first(plans, now) do
    plans
    |> Enum.reduce_while([], fn plan, skipped ->
      case start_host(plan, now) do
        {:proposed, _, _, _} = proposed -> {:halt, {proposed, Enum.reverse(skipped)}}
        {:not_started, server, reason} -> {:cont, [{server, reason} | skipped]}
      end
    end)
    |> case do
      {proposed, []} -> proposed
      {proposed, skipped} -> Tuple.insert_at(proposed, tuple_size(proposed), {:skipped, skipped})
      skipped when is_list(skipped) -> {:none_started, Enum.reverse(skipped)}
    end
  end

  defp no_fusebox?(plan), do: Enum.any?(plan["blockers"] || [], &(&1["blocker"] == "no_fusebox_executor"))

  defp reboot_step?(plan), do: Enum.any?(plan["steps"] || [], &(&1["action"] == "reboot_host"))

  defp unattestable_prereqs(plan) do
    (plan["human_prerequisites"] || [])
    |> Enum.map(& &1["action"])
    |> Enum.reject(&(&1 in @attestable_prereqs))
  end

  defp start_host(plan, now) do
    server = plan["server"]
    kernel = get_in(plan, ["pending", "kernel_installed"]) || "pending"
    base = "#{@prefix}#{server}/#{kernel}/#{Date.to_iso8601(DateTime.to_date(now))}"

    with {:ok, evidence} <- attest_nftables(server),
         {:ok, dry} <- run_dry(base, server, plan),
         {:ok, real} <- author_real(base, server, plan, evidence, dry) do
      {:proposed, server, real.id, real.status}
    else
      {:error, reason} -> {:not_started, server, reason}
    end
  end

  # --- a host only a human can unblock ---------------------------------------

  # B-1817: a skipped host used to end in this tick's log line and nowhere else.
  # a compute host held the Patroni leader with a stale kernel from 2026-10-01; the
  # campaign returned {:leader_needs_switchover, "server5"} every 10 minutes for
  # eight days while the proposal queue — the place a human and the SRE agent
  # look — stayed empty and read as "nothing to do". Now the skip files ONE
  # finding, deduped per {server, kernel} by AgentFindingFile's source key, so a
  # new kernel re-raises and an open ticket is never duplicated. Once the human
  # step is done (the leader moves), the next tick raises the host as usual.
  defp surface({:leader_needs_switchover, server} = result, fleet_plan),
    do: with_finding(result, plan_for(fleet_plan, server))

  defp surface({:needs_human, server, _prereqs} = result, fleet_plan),
    do: with_finding(result, plan_for(fleet_plan, server))

  defp surface(result, _fleet_plan), do: result

  defp with_finding(result, nil), do: result

  defp with_finding(result, plan) do
    case file_finding(human_finding(plan)) do
      {:ok, %{"number" => number}} ->
        Tuple.insert_at(result, tuple_size(result), {:finding, number})

      other ->
        Tuple.insert_at(result, tuple_size(result), {:finding_failed, other})
    end
  end

  defp plan_for(%{"plans" => plans}, server), do: Enum.find(plans, &(&1["server"] == server))
  defp plan_for(_, _), do: nil

  @doc """
  The `file_agent_finding` arguments for a reboot the campaign will not raise
  because a human prerequisite stands in the way (pure).
  """
  def human_finding(plan) do
    server = plan["server"]
    kernel = get_in(plan, ["pending", "kernel_installed"]) || "pending"
    running = get_in(plan, ["pending", "kernel_running"])

    steps = Enum.reject(plan["human_prerequisites"] || [], &(&1["action"] in @attestable_prereqs))

    %{
      trigger_type: @trigger_type,
      trigger_id: "#{@prefix}#{server}/#{kernel}/human-prerequisite",
      title:
        "Reboot campaign is waiting on a human for #{server}: " <>
          Enum.map_join(steps, " + ", & &1["action"]),
      summary:
        "#{server} needs a reboot (#{plan["why"] || "kernel #{running} running, #{kernel} installed"}) " <>
          "and the rolling reboot campaign skips it on every tick: " <>
          Enum.map_join(steps, " ", &"`#{&1["action"]}` — #{&1["why"]}") <>
          " Until this is done the host stays on its old kernel and no proposal will appear " <>
          "on /approvals for it.",
      recommended_action:
        Enum.map_join(steps, " Then ", &"`#{&1["command"] || &1["action"]}`.") <>
          " The next campaign tick (every 10 min) then raises the dry run and the reboot " <>
          "proposal for #{server} by itself.",
      severity: "warning",
      runbook: "host-updates-pending.md"
    }
  end

  defp file_finding(args) do
    OpsCenter.Domain.AgentFindingFile
    |> Ash.ActionInput.for_action(:file, args)
    |> Ash.run_action(authorize?: false)
  rescue
    e -> {:error, Exception.message(e)}
  end

  # --- the pre-reboot check --------------------------------------------------

  @doc false
  def attest_nftables(server) do
    with :ok <- no_drift_alert(server),
         {:ok, _} <- rpc(server, Fusebox.HostPrecheck, :nftables, []) do
      {:ok,
       "nftables: `nft -c -f /etc/nftables.conf` passed on #{server} and no " <>
         "host_config_drift / host_file_integrity_drift alert is active (checked by RebootCampaign " <>
         "at #{DateTime.to_iso8601(DateTime.utc_now())}) — the on-disk, baselined ruleset will load at boot."}
    else
      {:error, reason} -> {:error, {:nftables_not_attested, reason}}
      other -> {:error, {:nftables_not_attested, other}}
    end
  end

  defp no_drift_alert(server) do
    Alert
    |> Ash.Query.filter(alert_type in ^@drift_alerts and status != :resolved)
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&String.contains?(&1.service_name || "", server))
    |> case do
      [] -> :ok
      drift -> {:error, {:config_drift, Enum.map(drift, & &1.service_name)}}
    end
  end

  # --- proposals -------------------------------------------------------------

  defp run_dry(base, server, plan) do
    tid = base <> "/dry-run"

    proposal =
      existing(tid) ||
        author!(
          tid,
          server,
          "Dry run: recompute #{server}'s reboot preconditions.",
          plan["why"],
          %{
            "server" => server,
            "dry_run" => true,
            # The dry run runs EVERY precondition, so it carries the same
            # downtime acceptance and attestation the real reboot will.
            "accept_downtime" => single_homed(plan),
            "prerequisites_attested" => true
          }
        )

    proposal = if proposal.status == :approved, do: dispatched(proposal), else: proposal

    case proposal.status do
      :executed -> {:ok, proposal}
      status -> {:error, {:dry_run, status, proposal.outcome}}
    end
  end

  defp author_real(base, server, plan, evidence, dry) do
    proposal =
      existing(base) ||
        author!(
          base,
          server,
          "Reboot #{server} onto kernel #{get_in(plan, ["pending", "kernel_installed"]) || "?"} " <>
            "(rolling kernel update; one host at a time).",
          [
            plan["why"],
            evidence,
            "Dry run #{dry.id}: #{dry.outcome}",
            downtime_note(plan)
          ]
          |> Enum.reject(&is_nil/1)
          |> Enum.join("\n\n"),
          %{
            "server" => server,
            "accept_downtime" => single_homed(plan),
            "prerequisites_attested" => true
          }
        )

    {:ok, proposal}
  end

  defp author!(trigger_id, server, action, diagnosis, args) do
    {:ok, proposal} =
      Proposals.author(
        %{
          trigger_type: @trigger_type,
          trigger_id: trigger_id,
          scope_key: "server:#{server}",
          proposed_action: action,
          diagnosis: diagnosis,
          tool_name: "reboot_host",
          tool_args: args,
          memory_refs: []
        },
        nil
      )

    AutoApprove.apply(proposal)
  end

  defp dispatched(proposal) do
    case Executor.dispatch_approved(proposal, nil) do
      {:ok, updated} -> updated
      _ -> reload(proposal)
    end
  end

  defp dispatch(proposal) do
    case Executor.dispatch_approved(proposal, nil) do
      {:ok, updated} -> {updated.status, updated.outcome}
      other -> other
    end
  end

  defp existing(trigger_id) do
    AgentActionProposal
    |> Ash.Query.filter(trigger_type == @trigger_type and trigger_id == ^trigger_id and tool_name == "reboot_host")
    |> Ash.read!(authorize?: false)
    |> List.first()
  end

  defp reload(proposal) do
    case AgentActionProposal.get(proposal.id, authorize?: false) do
      {:ok, p} -> p
      _ -> proposal
    end
  end

  defp campaign_proposals(now) do
    since = DateTime.shift(now, second: -@lookback_s)

    AgentActionProposal
    |> Ash.Query.filter(trigger_type == @trigger_type and tool_name == "reboot_host" and inserted_at > ^since)
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&String.starts_with?(&1.trigger_id || "", @prefix))
  end

  defp settling?(props, now) do
    Enum.any?(props, fn p ->
      not dry_run?(p) and p.status == :executed and is_struct(p.executed_at, DateTime) and
        DateTime.diff(now, p.executed_at) < @settle_s
    end)
  end

  defp dry_run?(p), do: (p.tool_args || %{})["dry_run"] == true
  defp server_of(p), do: (p.tool_args || %{})["server"]

  defp single_homed(plan) do
    Enum.flat_map(plan["cautions"] || [], fn
      %{"caution" => "single_homed_services", "projects" => ps} -> ps
      _ -> []
    end)
  end

  defp downtime_note(plan) do
    case single_homed(plan) do
      [] -> nil
      ps -> "Single-homed on this host (down for the reboot, ~14 min): #{Enum.join(ps, ", ")}."
    end
  end

  @doc false
  def in_window?(now) do
    {from, to} = window_utc()
    now.hour >= from and now.hour < to
  end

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

  defp config, do: Application.get_env(:ops_center, :reboot_campaign, [])
end
