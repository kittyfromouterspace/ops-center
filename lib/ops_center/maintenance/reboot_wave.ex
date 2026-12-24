defmodule OpsCenter.Maintenance.RebootWave do
  @moduledoc """
  B-3042 (B-3041 slice 2): the engine behind `start_reboot_wave` /
  `reboot_wave_status`. A wave is a durable `Domain.RebootWave` row; this
  module decides what it contains and advances it, one step per tick
  (`Maintenance.RebootWaveWorker`).

  ## What the caller does NOT do

  The agent calls `start/1` and reads `status/0`. It never chooses hosts, an
  order, or whether a precondition is satisfied: the hosts and their order come
  from `Planner.fleet_plan/2` (blocked hosts out, Patroni leader last, compute
  hosts serialised), and every precondition is a coded assertion below.

  ## Dry run vs real

    * **Dry run** (the default) runs the full preflight for every host now and
      stores the verdicts as a completed wave. It reboots nothing and occupies
      no slot. Repeated within #{div(15 * 60, 60)} min for the same targets it
      returns the recent one instead of writing another row.
    * **Real** creates the ONE active wave (unique `active_slot`) and walks it
      host by host: `pending → awaiting_approval → verifying → done`. The
      reboot itself is the existing, fenced path — a `reboot_host` proposal,
      approved (human, or slice 5's wave-scoped policy), dispatched through
      `Executor` into `Dispatcher.reboot_host/2` (recomputed plan, fleet
      lease, `Fusebox.HostReboot`, `RebootVerify`).

  ## Preflight (refuse with a reason, never skip silently)

    * the host is a `:server` (B-3043) — a `:vm` is `excluded`, with the
      human recipe, and never enters the walk;
    * the Patroni leader is no longer a refusal (B-3045): its preflight is
      `PatroniSwitchover.preflight/1` (majority view, a streaming lag-0
      candidate without `nofailover`, an active slot, the REST credential);
      the switchover itself runs right after the reboot is approved and is
      verified before the reboot is dispatched;
    * no human prerequisite other than the nftables role, which is PROVEN
      (`RebootCampaign.attest_nftables/1`: `nft -c` + no drift alert);
    * `Dispatcher.reboot_host(dry_run: true)` passes — the dispatcher's own
      fences, recomputed from live facts.

  ## Abort

  Any failed preflight, a rejected or failed proposal, a dispatch error, or a
  host that has not proven its new kernel (and released the fleet lease) within
  #{div(75 * 60, 60)} min aborts the WHOLE wave: no next host, no retry. The
  reason is durable on the row. Starting again builds a new wave from live
  facts, so a host already rebooted is no longer a target — a resume cannot
  double-reboot.
  """

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Executor
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.MaintenancePlan
  alias OpsCenter.Domain.RebootWave, as: Wave
  alias OpsCenter.Maintenance.Dispatcher
  alias OpsCenter.Maintenance.Planner
  alias OpsCenter.Maintenance.QuietWindow
  alias OpsCenter.Maintenance.RebootCampaign
  alias OpsCenter.Repo

  # --- the MCP surface --------------------------------------------------------

  require Ash.Query
  require Logger

  @trigger_type "maintenance"
  @prefix "reboot-wave/"
  @dry_run_reuse_s 15 * 60
  @verify_deadline_s 75 * 60
  # apply_nftables_role is PROVEN (nft -c + no drift alert); patroni_switchover is
  # PERFORMED by the wave (B-3045). Neither is left for a human.
  @attestable_prereqs ["apply_nftables_role", "patroni_switchover"]
  @patroni_hold_states ~w(verifying)
  @terminal ~w(done excluded)

  @doc "Start or resume a wave. See `Domain.RebootWave` `:start`."
  @spec start(keyword()) :: {:ok, map()}

  # --- targets (pure) ---------------------------------------------------------

  def start(opts \\ []) do
    dry_run = Keyword.get(opts, :dry_run, true)
    started_by = Keyword.get(opts, :started_by, "system")
    now = Keyword.get(opts, :now, DateTime.utc_now())

    result =
      if dry_run,
        do: start_dry(started_by, now),
        else: start_real(started_by, now)

    {:ok, render(result)}
  end

  @doc "The active wave, else the most recent one, rendered for MCP."
  @spec status() :: map()
  def status do
    # 2026-11-24: a dry run started after a real wave (14:24 vs 14:12) hid the
    # real wave's outcome. The active wave first, then the latest REAL wave,
    # and only then a dry run.
    case active() || latest(false) || latest() do
      nil -> %{"wave" => nil, "note" => "No reboot wave has run yet."}
      wave -> %{"wave" => wave_map(wave)}
    end
  end

  @doc """
  The wave's hosts from a `Planner.fleet_plan/2` result (pure), in fleet order:
  every host whose plan carries a `reboot_host` step. A blocked `:vm` host is
  `excluded`; a blocked `:server` host is returned under `:blocked` so the real
  wave refuses rather than skipping it.
  """
  def targets(%{"plans" => plans} = fleet_plan) do
    rebootable = Enum.filter(plans, &reboot_step?/1)
    blocked = Enum.filter(fleet_plan["blocked"] || [], &reboot_step?/1)

    {vm_blocked, server_blocked} = Enum.split_with(blocked, &vm_blocker?/1)

    %{
      hosts:
        Enum.map(rebootable, &host_entry(&1, "pending")) ++
          Enum.map(vm_blocked, &excluded_entry/1),
      blocked: Enum.map(server_blocked, &%{"server" => &1["server"], "blockers" => blocker_names(&1)})
    }
  end

  def targets(_), do: %{hosts: [], blocked: []}

  @doc "The dedupe key: sorted `server@kernel` for every host the wave would reboot (pure)."
  def target_key(hosts) do
    hosts
    |> Enum.reject(&(&1["state"] == "excluded"))
    |> Enum.map(&"#{&1["server"]}@#{&1["kernel_target"]}")
    |> Enum.sort()
    |> Enum.join(",")
  end

  defp host_entry(plan, state) do
    %{
      "server" => plan["server"],
      "host_type" => "server",
      "kernel_running" => get_in(plan, ["pending", "kernel_running"]),
      "kernel_target" => get_in(plan, ["pending", "kernel_installed"]) || "pending",
      "patroni_leader" => leader?(plan),
      "patroni_member" => patroni_member?(plan["server"]),
      "accept_downtime" => single_homed(plan),
      "state" => state,
      "reason" => nil
    }
  end

  # --- preflight ----------------------------------------------------------------

  defp excluded_entry(plan) do
    plan
    |> host_entry("excluded")
    |> Map.merge(%{
      "host_type" => "vm",
      "reason" =>
        "vm_no_fusebox_executor: #{plan["server"]} is a vm (B-3043) with no fusebox, so no agent " <>
          "path can reboot it. Human recipe: runbook host-updates-pending.md, 'Is this host a server " <>
          "or a vm?'. For server3 reboot only while no server-type Patroni member is in maintenance " <>
          "(raft quorum). B-3047 owns an agent path."
    })
  end

  defp reboot_step?(plan), do: Enum.any?(plan["steps"] || [], &(&1["action"] == "reboot_host"))

  defp vm_blocker?(plan) do
    Enum.any?(plan["blockers"] || [], &(&1["blocker"] == "no_fusebox_executor"))
  end

  defp blocker_names(plan), do: Enum.map(plan["blockers"] || [], & &1["blocker"])

  defp leader?(plan), do: Enum.any?(plan["cautions"] || [], &(&1["caution"] == "patroni_leader"))

  defp single_homed(plan) do
    Enum.flat_map(plan["cautions"] || [], fn
      %{"caution" => "single_homed_services", "projects" => ps} -> ps
      _ -> []
    end)
  end

  @doc """
  Every coded precondition for ONE host's reboot. `{:ok, evidence}` or
  `{:refuse, code, detail}` — never a silent skip.
  """
  def preflight(plan) do
    server = plan["server"]

    if leader?(plan) do
      # The Dispatcher refuses the leader by design (it never moves Patroni), so
      # its dry run can only pass AFTER the switchover; the dispatch re-runs it.
      with :ok <- no_unattestable_prereqs(plan),
           :ok <- quorum_fence(server),
           :ok <- sql_redis_mod().fence(server),
           {:ok, nft} <- attest(server),
           {:ok, patroni} <- switchover_preflight(server) do
        {:ok,
         Enum.join(
           [nft, patroni, "dispatcher: re-checked at dispatch, after the switchover"],
           "\n\n"
         )}
      end
    else
      with :ok <- no_unattestable_prereqs(plan),
           :ok <- quorum_fence(server),
           :ok <- sql_redis_mod().fence(server),
           {:ok, nft} <- attest(server),
           {:ok, dry} <- dispatcher_dry_run(server, plan) do
        {:ok, Enum.join([nft, dry], "\n\n")}
      end
    end
  end

  # B-3047: only a Patroni voter's reboot can cost raft quorum.
  defp quorum_fence(server) do
    if patroni_member?(server), do: switchover_mod().quorum_fence(server), else: :ok
  end

  defp switchover_preflight(server) do
    case switchover_mod().preflight(server) do
      {:ok, _candidate, evidence} -> {:ok, evidence}
      {:refuse, code, detail} -> {:refuse, code, detail}
    end

    # --- dry run --------------------------------------------------------------
  end

  defp no_unattestable_prereqs(plan) do
    case (plan["human_prerequisites"] || [])
         |> Enum.map(& &1["action"])
         |> Enum.reject(&(&1 in @attestable_prereqs)) do
      [] ->
        :ok

      prereqs ->
        {:refuse, "human_prerequisite", "#{plan["server"]} needs: #{Enum.join(prereqs, ", ")}"}
    end
  end

  defp attest(server) do
    case attest_fun().(server) do
      {:ok, evidence} -> {:ok, evidence}
      {:error, reason} -> {:refuse, "nftables_not_attested", inspect(reason)}
    end
  end

  defp dispatcher_dry_run(server, plan) do
    case dry_run_fun().(server,
           dry_run: true,
           accept_downtime: single_homed(plan),
           prerequisites_attested: true
         ) do
      {:ok, outcome} -> {:ok, outcome}
      {:error, reason} -> {:refuse, "dispatcher_refused", inspect(reason)}
    end
  end

  defp start_dry(started_by, now) do
    fleet = fleet_plan()
    %{hosts: hosts, blocked: blocked} = targets(fleet)

    cond do
      hosts == [] and blocked == [] ->
        {:nothing_to_reboot, nil}

      recent = recent_dry_run(target_key(hosts), now) ->
        {:recent_dry_run, recent}

      true ->
        plans = Map.new(fleet["plans"] || [], &{&1["server"], &1})

        verdicts =
          Enum.map(hosts, fn
            %{"state" => "excluded"} = h ->
              h

            h ->
              case {quiet(h), preflight(plans[h["server"]])} do
                {_, {:refuse, code, detail}} ->
                  %{h | "state" => "refused", "reason" => "#{code}: #{detail}"}

                # B-3044: every precondition passes, but work is in flight now;
                # the real wave would hold this host until it is quiet.
                {{:wait, code, detail}, {:ok, _}} ->
                  %{h | "state" => "waiting", "reason" => "#{code}: #{detail}"}

                {:ok, {:ok, evidence}} ->
                  %{h | "state" => "passed", "reason" => evidence}
              end
          end) ++
            Enum.map(blocked, &blocked_entry/1)

        {:ok, wave} =
          Wave.create_wave(
            %{
              target_key: target_key(hosts),
              dry_run: true,
              status: :completed,
              active_slot: nil,
              hosts: verdicts,
              started_by: started_by,
              completed_at: now,
              events: [event(now, "dry_run", summary(verdicts))]
            },
            authorize?: false
          )

        {:dry_run_completed, wave}
    end
  end

  defp blocked_entry(%{"server" => server, "blockers" => names}) do
    %{
      "server" => server,
      "host_type" => "server",
      "state" => "refused",
      "reason" => "host_blocked: #{Enum.join(names, ", ")}"
    }
  end

  # --- real wave --------------------------------------------------------------

  defp recent_dry_run(key, now) do
    since = DateTime.shift(now, second: -@dry_run_reuse_s)

    Wave
    |> Ash.Query.filter(dry_run == true and target_key == ^key and completed_at > ^since)
    |> Ash.Query.sort(completed_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
  end

  defp start_real(started_by, now) do
    case active() do
      %Wave{} = wave ->
        {:resumed, wave}

      nil ->
        if Dispatcher.reboot_mode() == :authoritative,
          do: create_real(started_by, now),
          else:
            {:refused,
             "reboot_actuation_disabled: REBOOT_RUNG_MODE is not authoritative on ops_center, so no " <>
               "real reboot can dispatch. Run the dry run, or have the operator enable it."}
    end
  end

  defp create_real(started_by, now) do
    %{hosts: hosts, blocked: blocked} = targets(fleet_plan())
    key = target_key(hosts)

    cond do
      blocked != [] ->
        {:refused,
         "host_blocked: " <>
           Enum.map_join(blocked, "; ", &"#{&1["server"]} (#{Enum.join(&1["blockers"], ", ")})")}

      key == "" ->
        {:nothing_to_reboot, nil}

      done = finished_real(key) ->
        {:already_done, done}

      true ->
        attrs = %{
          target_key: key,
          dry_run: false,
          status: :active,
          active_slot: true,
          hosts: hosts,
          started_by: started_by,
          events: [event(now, "started", "#{started_by}: #{key}")]
        }

        case Wave.create_wave(attrs, authorize?: false) do
          {:ok, wave} ->
            Logger.warning("RebootWave #{wave.id} STARTED by #{started_by}: #{key}")
            {:started, wave |> raise_gate(now) |> advance(now)}

          # Lost the race for the one active slot: resume the winner.
          {:error, _} ->
            case active() do
              %Wave{} = wave -> {:resumed, wave}
              nil -> {:refused, "could_not_create_wave"}
            end
        end
    end
  end

  defp finished_real(key) do
    Wave
    |> Ash.Query.filter(dry_run == false and status == :completed and target_key == ^key)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
  end

  @doc "Advance the active wave by one step. `:idle` when there is none."
  def tick(now \\ DateTime.utc_now()) do
    case active() do
      nil -> :idle
      wave -> advance(wave, now)
    end
  end

  defp advance(wave, now) do
    case Enum.find_index(wave.hosts, &(&1["state"] not in @terminal)) do
      nil ->
        complete(wave, now)

      i ->
        case gate(wave) do
          # --- the tick ----------------------------------------------------------------
          :open -> step(wave, i, Enum.at(wave.hosts, i), now)
          :waiting -> wave
          {:closed, reason} -> abort(wave, i, reason, now)
        end
    end
  end

  # --- the wave's one human gate (B-3046) ---------------------------------------

  # A real wave raises ONE `reboot_wave` proposal naming every host and its order.
  # Nothing is walked until a person approves it; that approval is what
  # `Agent.WaveReboot` honours for each host's reboot_host proposal.
  defp raise_gate(wave, now) do
    walk = Enum.reject(wave.hosts, &(&1["state"] == "excluded"))

    attrs = %{
      trigger_type: @trigger_type,
      trigger_id: "#{@prefix}#{wave.id}/approval",
      scope_key: "reboot_wave:#{wave.id}",
      proposed_action:
        "Approve reboot wave #{wave.id}: " <>
          Enum.map_join(walk, " → ", &gate_label/1) <>
          ". One approval covers every host; each host is preflighted again and verified " <>
          "before the next, and any failed check aborts the wave.",
      diagnosis: gate_diagnosis(wave),
      tool_name: "reboot_wave",
      tool_args: %{
        "wave_id" => wave.id,
        "target_key" => wave.target_key,
        "hosts" => Enum.map(walk, & &1["server"])
      },
      memory_refs: []
    }

    case existing_proposal(attrs.trigger_id) || author(attrs) do
      %AgentActionProposal{} = p ->
        {:ok, wave} =
          Wave.record(
            wave,
            %{
              approval_proposal_id: p.id,
              events:
                wave.events ++
                  [event(now, "gate_raised", "awaiting one approval: proposal #{p.id}")]
            },
            authorize?: false
          )

        wave

      other ->
        abort(wave, 0, "could not raise the wave approval: #{inspect(other)}", now)
    end
  end

  defp gate_label(h) do
    "#{h["server"]} (#{h["kernel_running"]} → #{h["kernel_target"]}" <>
      if(h["patroni_leader"], do: "; Patroni leader, switched over first", else: "") <>
      case h["accept_downtime"] do
        [_ | _] = ps -> "; down ~14 min: #{Enum.join(ps, ", ")}"
        _ -> ""
      end <> ")"
  end

  defp gate_diagnosis(wave) do
    excluded = Enum.filter(wave.hosts, &(&1["state"] == "excluded"))

    [
      "Targets: #{wave.target_key}.",
      "Order is the fleet plan's: blocked hosts out, Patroni leader last, compute hosts serialised.",
      if(excluded != [],
        do: "Excluded (vm, human recipe): #{Enum.map_join(excluded, ", ", & &1["server"])}."
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  # A wave created before B-3046 has no gate: its hosts are approved one by one.
  defp gate(%Wave{approval_proposal_id: nil}), do: :open

  defp gate(%Wave{approval_proposal_id: id}) do
    case reload_proposal(id) do
      %{status: s} when s in [:approved, :executed] -> :open
      %{status: s} when s in [:awaiting_approval, :draft] -> :waiting
      %{status: s, approval_reason: why} -> {:closed, "wave approval #{s}: #{why}"}
      nil -> {:closed, "wave approval proposal #{id} vanished"}
    end
  end

  defp step(wave, i, %{"state" => "pending"} = host, now) do
    case plan_for(host["server"]) do
      nil ->
        put_host(
          wave,
          i,
          %{"state" => "done", "reason" => "no longer owes a reboot"},
          now,
          "host_done"
        )

      plan ->
        if reboot_step?(plan) do
          # B-3044: the quiet window comes first — work in flight is a WAIT
          # (re-checked every tick), not a failed assertion.
          case quiet(host) do
            :ok ->
              case preflight(plan) do
                {:ok, evidence} ->
                  raise_proposal(wave, i, host, plan, evidence, now)

                {:refuse, code, detail} ->
                  abort(wave, i, "#{host["server"]}: #{code}: #{detail}", now)
              end

            {:wait, code, detail} ->
              wait_for_quiet(wave, i, host, "#{code}: #{detail}", now)
          end
        else
          put_host(
            wave,
            i,
            %{"state" => "done", "reason" => "no longer owes a reboot"},
            now,
            "host_done"
          )
        end
    end
  end

  defp step(wave, i, %{"state" => "awaiting_approval"} = host, now) do
    case reload_proposal(host["proposal_id"]) do
      %{status: :awaiting_approval} ->
        wave

      %{status: :approved} = p ->
        # B-3044: re-check the quiet window at the moment of action; something
        # may have started since the preflight. Hold the approved reboot.
        case quiet(host) do
          {:wait, code, detail} ->
            wait_for_quiet(wave, i, host, "#{code}: #{detail}", now)

          :ok ->
            case maybe_switchover(host) do
              :ok -> dispatch(wave, i, host, p, now)
              {:abort, reason} -> abort(wave, i, "#{host["server"]}: #{reason}", now)
            end
        end

      %{status: :executing} ->
        wave

      %{status: :executed} ->
        put_host(
          wave,
          i,
          %{"state" => "verifying", "dispatched_at" => DateTime.to_iso8601(now)},
          now,
          "dispatched"
        )

      %{status: status, outcome: outcome} ->
        abort(wave, i, "#{host["server"]}: proposal #{status}: #{outcome}", now)

      nil ->
        abort(wave, i, "#{host["server"]}: proposal #{host["proposal_id"]} vanished", now)
    end
  end

  defp step(wave, i, %{"state" => "verifying"} = host, now) do
    plan = plan_for(host["server"])
    running = plan && get_in(plan, ["pending", "kernel_running"])

    cond do
      plan != nil and not reboot_step?(plan) and running == host["kernel_target"] and
        fleet_lease_free?() and patroni_back?(host) and sql_redis_back?(host) ->
        put_host(
          wave,
          i,
          %{"state" => "done", "reason" => "running #{running}"},
          now,
          "host_done"
        )

      verify_overdue?(host, now) ->
        abort(
          wave,
          i,
          "#{host["server"]}: not verified within #{div(@verify_deadline_s, 60)} min " <>
            "(running #{running || "?"}, expected #{host["kernel_target"]})",
          now
        )

      true ->
        wave
    end
  end

  defp dispatch(wave, i, host, proposal, now) do
    case dispatch_fun().(proposal, nil) do
      {:ok, %{status: :executed}} ->
        put_host(
          wave,
          i,
          %{"state" => "verifying", "dispatched_at" => DateTime.to_iso8601(now)},
          now,
          "dispatched"
        )

      {:ok, %{status: status, outcome: outcome}} ->
        abort(wave, i, "#{host["server"]}: dispatch ended #{status}: #{outcome}", now)

      other ->
        abort(wave, i, "#{host["server"]}: dispatch failed: #{inspect(other)}", now)
    end
  end

  # B-3045: the leader's switchover runs AFTER the reboot is approved (the one
  # human gate) and immediately before the dispatch, so leadership is never moved
  # for a reboot that then does not happen. Re-checked live: a host that is not
  # (or no longer) the leader needs nothing. Any failed assertion aborts the wave.
  defp maybe_switchover(host) do
    # B-3047: re-check the quorum fence at the moment of action; a human may be
    # rebooting the db voter between the approval and this dispatch.
    # B-47: the MySQL and Redis majorities are fenced the same way, and their
    # primary/master moves after Patroni's leader, just before the dispatch.
    with :ok <- refusal_to_abort(quorum_fence(host["server"])),
         :ok <- refusal_to_abort(sql_redis_mod().fence(host["server"])),
         :ok <- do_switchover(host) do
      sql_redis_switch(host)
    end
  end

  defp refusal_to_abort(:ok), do: :ok
  defp refusal_to_abort({:refuse, code, detail}), do: {:abort, "#{code}: #{detail}"}

  defp sql_redis_switch(host) do
    case sql_redis_mod().switch(host["server"]) do
      {:ok, evidence} ->
        Logger.info("[RebootWave] #{host["server"]}: #{evidence}")
        :ok

      {:error, code, detail} ->
        {:abort, "#{code}: #{detail}"}
    end
  end

  defp do_switchover(host) do
    if leader_now?(host["server"]) do
      case switchover_mod().switchover(host["server"]) do
        {:ok, _evidence} -> :ok
        {_, code, detail} -> {:abort, "#{code}: #{detail}"}
      end
    else
      :ok
    end
  end

  defp leader_now?(server) do
    case plan_for(server) do
      nil -> false
      plan -> leader?(plan)
    end
  end

  defp raise_proposal(wave, i, host, plan, evidence, now) do
    server = host["server"]

    attrs = %{
      trigger_type: @trigger_type,
      trigger_id: "#{@prefix}#{wave.id}/#{server}",
      scope_key: "server:#{server}",
      proposed_action:
        "Reboot #{server} onto kernel #{host["kernel_target"]} (reboot wave #{wave.id}; one host at a time).",
      diagnosis: Enum.join(Enum.reject([plan["why"], evidence], &is_nil/1), "\n\n"),
      tool_name: "reboot_host",
      tool_args: %{
        "server" => server,
        "accept_downtime" => single_homed(plan),
        "prerequisites_attested" => true,
        "wave_id" => wave.id
      },
      memory_refs: []
    }

    case existing_proposal(attrs.trigger_id) || author(attrs) do
      %AgentActionProposal{} = p ->
        put_host(
          wave,
          i,
          %{"state" => "awaiting_approval", "proposal_id" => p.id},
          now,
          "proposed"
        )

      other ->
        abort(wave, i, "#{server}: could not author proposal: #{inspect(other)}", now)
    end
  end

  defp author(attrs) do
    case Proposals.author(attrs, nil) do
      {:ok, p} -> AutoApprove.apply(p)
      other -> other
    end
  end

  defp existing_proposal(trigger_id) do
    AgentActionProposal
    |> Ash.Query.filter(trigger_type == @trigger_type and trigger_id == ^trigger_id)
    |> Ash.read_one!(authorize?: false)
  end

  defp reload_proposal(nil), do: nil

  defp reload_proposal(id) do
    case AgentActionProposal.get(id, authorize?: false) do
      {:ok, p} -> p
      _ -> nil
    end
  end

  defp verify_overdue?(%{"dispatched_at" => at}, now) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, t, _} -> DateTime.diff(now, t) > @verify_deadline_s
      _ -> true
    end
  end

  defp verify_overdue?(_, _), do: true

  defp quiet(host), do: QuietWindow.check(host["server"], patroni_member: host["patroni_member"] == true)

  # Hold the host (its state is unchanged) until it is quiet, recording the
  # blocker. An event is written only when the blocker CHANGES, so a long wait
  # is one line, not one per tick. Past max_wait_s the wave aborts, naming it.
  defp wait_for_quiet(wave, i, host, reason, now) do
    since = parse_ts(host["waiting_since"]) || now
    waited = DateTime.diff(now, since)

    if waited > QuietWindow.max_wait_s() do
      abort(
        wave,
        i,
        "#{host["server"]}: quiet_window_timeout after #{div(waited, 60)} min: #{reason}",
        now
      )

      # --- the quiet window (B-3044) -------------------------------------------------
    else
      # The blocker text carries each job's running minutes, so comparing it raw
      # logged an event every tick (2026-11-24: ~45 lines for one wait). Compare
      # the blocker code and the SET of jobs instead.
      changed? = blocker_key(host["waiting_on"]) != blocker_key(reason)

      updated =
        Map.merge(host, %{"waiting_on" => reason, "waiting_since" => DateTime.to_iso8601(since)})

      events =
        if changed?,
          do: wave.events ++ [event(now, "waiting", "#{host["server"]}: #{reason}")],
          else: wave.events

      {:ok, wave} =
        Wave.record(wave, %{hosts: List.replace_at(wave.hosts, i, updated), events: events}, authorize?: false)

      wave
    end
  end

  @doc false
  # "code: detail a (12 min), b (3 min)" -> {"code", ["a", "b"]} (pure).
  def blocker_key(nil), do: nil

  def blocker_key(reason) when is_binary(reason) do
    case String.split(reason, ": ", parts: 2) do
      [code, detail] ->
        # The job list follows the LAST ": " ("running on the host: a, b").
        items =
          detail
          |> String.split(": ")
          |> List.last()
          |> String.replace(~r/\s*\(\d+ min\)/, "")
          |> String.split(", ")
          |> Enum.map(&String.trim/1)
          |> Enum.sort()

        {code, items}

      [code] ->
        {code, []}
    end
  end

  defp parse_ts(nil), do: nil

  defp parse_ts(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> t
      _ -> nil
    end
  end

  # B-3045: a Patroni member is done only once the majority view has it back as a
  # streaming replica at lag 0, so the next host never starts while the cluster
  # is a voter short.
  defp patroni_back?(%{"patroni_member" => true, "server" => server}), do: switchover_mod().rejoined?(server) == :ok

  defp patroni_back?(_), do: true

  # B-47: and every MySQL member ONLINE, the Redis master with all its replicas.
  defp sql_redis_back?(host), do: sql_redis_mod().rejoined?(host["server"]) == :ok

  defp patroni_member?(server), do: server in patroni_voters()

  defp patroni_voters do
    case Application.get_env(:ops_center, :reboot_wave_patroni_voters) do
      names when is_list(names) -> names
      _ -> OpsCenter.Infrastructure.Patroni.configured_voter_names()
    end
  end

  @doc """
  True while an active real wave holds a Patroni member mid-reboot (from the
  dispatch until it rejoins). `Convergers.PatroniMember` stands down meanwhile,
  so the wave is the one writer acting on Patroni (B-3045, manifest §4).
  """
  def patroni_hold? do
    case active() do
      %Wave{hosts: hosts} ->
        Enum.any?(hosts, &(&1["patroni_member"] == true and &1["state"] in @patroni_hold_states))

      nil ->
        false
    end
  rescue
    _ -> false
  end

  defp fleet_lease_free? do
    case Repo.query(
           "SELECT count(*) FROM maintenance_leases WHERE name = 'fleet' AND expires_at > now()",
           []
         ) do
      {:ok, %{rows: [[0]]}} -> true
      _ -> false
    end
  end

  defp put_host(wave, i, changes, now, kind) do
    # A host that moves on is no longer waiting for quiet (B-3044).
    host =
      wave.hosts |> Enum.at(i) |> Map.drop(["waiting_on", "waiting_since"]) |> Map.merge(changes)

    hosts = List.replace_at(wave.hosts, i, host)

    events =
      wave.events ++ [event(now, kind, "#{host["server"]}: #{host["reason"] || host["state"]}")]

    {:ok, wave} = Wave.record(wave, %{hosts: hosts, events: events}, authorize?: false)
    wave
  end

  # --- state writes ---------------------------------------------------------

  defp abort(wave, i, reason, now) do
    Logger.error("RebootWave #{wave.id} ABORTED: #{reason}")
    host = wave.hosts |> Enum.at(i) |> Map.merge(%{"state" => "aborted", "reason" => reason})

    {:ok, wave} =
      Wave.record(
        wave,
        %{
          status: :aborted,
          active_slot: nil,
          abort_reason: reason,
          completed_at: now,
          hosts: List.replace_at(wave.hosts, i, host),
          events: wave.events ++ [event(now, "aborted", reason)]
        },
        authorize?: false
      )

    wave
  end

  defp complete(wave, now) do
    Logger.warning("RebootWave #{wave.id} COMPLETED: #{summary(wave.hosts)}")

    {:ok, wave} =
      Wave.record(
        wave,
        %{
          status: :completed,
          active_slot: nil,
          completed_at: now,
          events: wave.events ++ [event(now, "completed", summary(wave.hosts))]
        },
        authorize?: false
      )

    wave
  end

  defp event(now, kind, detail), do: %{"at" => DateTime.to_iso8601(now), "kind" => kind, "detail" => detail}

  defp summary(hosts), do: Enum.map_join(hosts, ", ", &"#{&1["server"]}=#{&1["state"]}")

  defp active do
    Wave
    |> Ash.Query.filter(status == :active)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
  end

  defp latest(dry_run) when is_boolean(dry_run) do
    Wave
    |> Ash.Query.filter(dry_run == ^dry_run)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
  end

  defp latest do
    Wave
    # --- reads ------------------------------------------------------------------
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
  end

  @doc "True while a real wave is active (RebootCampaign defers to it)."
  def active?, do: active() != nil

  defp plan_for(server) do
    fleet = fleet_plan()
    Enum.find((fleet["plans"] || []) ++ (fleet["blocked"] || []), &(&1["server"] == server))
  end

  defp render({outcome, wave}) when outcome in [:refused] and is_binary(wave),
    do: %{"outcome" => "refused", "reason" => wave, "wave" => nil}

  defp render({outcome, nil}), do: %{"outcome" => to_string(outcome), "wave" => nil}

  # --- rendering --------------------------------------------------------------
  defp render({outcome, %Wave{} = wave}), do: %{"outcome" => to_string(outcome), "wave" => wave_map(wave)}

  @doc false
  def wave_map(%Wave{} = w) do
    %{
      "id" => w.id,
      "status" => to_string(w.status),
      "dry_run" => w.dry_run,
      "target_key" => w.target_key,
      "hosts" => w.hosts,
      "abort_reason" => w.abort_reason,
      "started_by" => w.started_by,
      "started_at" => w.inserted_at && DateTime.to_iso8601(w.inserted_at),
      "completed_at" => w.completed_at && DateTime.to_iso8601(w.completed_at),
      "events" => w.events,
      "approval_proposal_id" => w.approval_proposal_id
    }
  end

  defp fleet_plan do
    case Application.get_env(:ops_center, :reboot_wave_fleet_plan_override) do
      fun when is_function(fun, 0) ->
        fun.()

      # --- seams (test overrides) ---------------------------------------------------

      _ ->
        {hosts, fleet} = MaintenancePlan.observe()
        Planner.fleet_plan(hosts, fleet)
    end
  end

  defp dispatch_fun,
    do: Application.get_env(:ops_center, :reboot_wave_dispatch_override) || (&Executor.dispatch_approved/2)

  defp sql_redis_mod,
    do: Application.get_env(:ops_center, :reboot_wave_sql_redis_mod) || OpsCenter.Maintenance.SqlRedisSwitchover

  defp switchover_mod,
    do: Application.get_env(:ops_center, :reboot_wave_switchover_mod) || OpsCenter.Maintenance.PatroniSwitchover

  defp attest_fun,
    do: Application.get_env(:ops_center, :reboot_wave_attest_override) || (&RebootCampaign.attest_nftables/1)

  defp dry_run_fun, do: Application.get_env(:ops_center, :reboot_wave_dry_run_override) || (&Dispatcher.reboot_host/2)
end
