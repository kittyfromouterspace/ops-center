defmodule OpsCenter.Maintenance.Dispatcher do
  @moduledoc """
  B-1567 (B-1539 slice 2) + B-1571 (slice 3): executes ONE approved
  maintenance step — the rungs of the maintenance ladder that can act, not
  just plan. Today: `restart_units` (via `restart_unit/2`) and
  `apply_updates` (via `apply_updates/3`).

  Called from `OpsCenter.Agent.Executor` for an approved proposal carrying
  `{tool_name: "restart_host_unit", tool_args: %{server: ..., unit: ...}}`.
  The proposal spine supplies the human approval; this module is everything
  that must STILL be true at the moment of action:

    1. **The plan is recomputed, now.** Preconditions are re-read from live
       facts at dispatch time, never trusted from proposal age — a human may
       approve a plan and the fleet may change underneath it within the 24 h
       approval window. A blocked plan (stale fact, unhealthy compute peer,
       Patroni unreadable) refuses.
    2. **The unit must be owed.** The unit has to sit in the recomputed plan's
       `restart_units` step — the dispatcher restarts what the host itself
       reports as mapping superseded libraries, never an arbitrary unit name.
    3. **The host must advertise it.** The unit has to appear in the host's
       own `Fusebox.Systemd.allowed_services/0` answer — asked, never mirrored
       (B-850/B-1049). A unit fusebox won't drive (or sudo won't permit) is
       refused here with the host's own answer quoted. `patroni.service` is
       refused by NAME before the host is asked (`@never_restart`, B-2525): a
       blind restart on the leader forces a failover. This used to rely on
       sudoers granting no patroni restart at all, but B-2525 grants one so the
       PatroniMember converger can act, which made the absence a broken fence.
    4. **One host in maintenance fleet-wide**, held as a `maintenance_leases`
       ROW with a TTL (B-1582): acquire is an atomic steal-if-expired INSERT,
       release a holder-scoped DELETE, and neither rides a DB transaction
       across the fusebox RPC. A transaction-scoped advisory lock held the
       checkout for the whole action, and DBConnection reaps any checkout
       older than its 15 s timeout — the transaction died mid-apply, the lock
       released while the work still ran, and the outcome rolled back into a
       false failure (the B-1571 real apply, proposal 3d569e51). B-1043's
       lesson stands: a per-process budget is not a fleet bound.
    5. **Verify against the lowest truth.** After the restart, `is-active` is
       asked of systemd directly until it answers `active` or the deadline
       passes — never the ~60 s pumped fact, which would read the PRE-change
       state and report a working restart as failed. For `fusebox.service`
       the self-action path (`schedule_self_action/2`) returns before the
       local BEAM dies, so the verify tolerates `badrpc` while the node is
       down and keeps polling until it returns.

  Test seams (`nil` in prod): `:maintenance_observe_override` and
  `:maintenance_fusebox_rpc_override` in `:ops_center` config — the same
  override pattern as `:reconciler_haproxy_up_override`.
  """

  alias OpsCenter.Agent.UnitRestart
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.MaintenancePlan
  alias OpsCenter.Domain.ManagedService
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Maintenance.IncidentLink
  alias OpsCenter.Maintenance.Planner
  alias OpsCenter.Repo
  alias OpsCenter.Topology

  require Ash.Query
  require Logger

  # The fleet-wide "one host in maintenance" fence. A row, not a lock, so the
  # lease survives a crashed dispatcher only until its TTL, never forever.
  @lease_name "fleet"

  # MUST exceed the longest possible RPC span (@apt_rpc_timeout_ms), or a slow
  # apply's lease can be stolen while its apt still runs on the host.
  @lease_ttl_seconds 900

  # Slice 4b: a reboot holds the fleet lease through boot + VM recovery, and its
  # verification gives up (keeping the lease to its TTL) after the deadline.
  @reboot_lease_ttl_seconds 60 * 60
  @reboot_verify_deadline_s 30 * 60

  @rpc_timeout_ms 30_000
  @verify_timeout_ms 120_000
  @verify_poll_ms 5_000

  # B-1571: apt on a real upgrade can take minutes (kernel + initramfs
  # rebuilds). Set wider than Fusebox.HostUpdates' own 10-minute apt bound so
  # the fusebox-side timeout is the one that fires, with its classification.
  @apt_rpc_timeout_ms 660_000
  @max_packages 50

  @doc """
  Restart `unit` on `server` as an approved maintenance step.

  Returns `{:ok, outcome}` with a human-readable result for the proposal
  record, or `{:error, reason}`. Every refusal fails toward declining.
  """
  @spec restart_unit(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def restart_unit(server, unit, opts \\ []) when is_binary(server) and is_binary(unit) do
    with_fleet_lease("restart_units", opts, fn ->
      result =
        case Keyword.get(opts, :incident) do
          nil -> guarded_restart(server, unit)
          link -> guarded_incident_restart(server, unit, link)
        end

      case result do
        {:ok, outcome} -> {:ok, outcome}
        {:error, reason} -> {:error, {:dispatch_refused, reason}}
      end
    end)
  end

  @doc """
  B-3220: restart a DECLARED host unit that is running but wedged.

  `restart_host_unit` is fenced to units a package upgrade left owing a
  restart; that fence is correct for the update campaign and is deliberately
  NOT widened. This sibling action has its own fence: the ManagedService row
  must be an enabled `:host_unit` naming this host, with `agent_restartable:
  true`, a per-row mode and a per-row hourly cap. Undeclared units, patroni and
  non-opted-in rows are refused with a named reason. The fleet lease and
  systemd verification are shared with `restart_unit/3`.
  """
  @spec restart_managed_unit(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def restart_managed_unit(server, unit, opts \\ []) when is_binary(server) and is_binary(unit) do
    with {:ok, svc} <- declared_unit(server, unit),
         :ok <- rate_ok?(svc, server, unit) do
      with_fleet_lease("restart_units", opts, fn ->
        case do_managed_restart(server, unit, svc) do
          :ok ->
            {:ok,
             "#{svc.restart_mode} of #{unit} on #{server}; systemctl is-active confirms active " <>
               "(verified against systemd directly, not the pumped fact)"}

          {:error, reason} ->
            {:error, {:dispatch_refused, reason}}
        end
      end)
    else
      # The row's `agent_restartable: true` IS the human's decision for this
      # unit — the generic restart_host_unit denylist does not apply here.
      {:error, reason} -> {:error, {:dispatch_refused, reason}}
    end
  end

  defp declared_unit(server, unit) do
    names = Enum.uniq([unit, String.replace_suffix(unit, ".service", "") <> ".service"])

    case ManagedService.list(authorize?: false) do
      {:ok, services} ->
        case Enum.find(services, fn svc ->
               svc.name in names and svc.kind == :host_unit and svc.enabled and
                 server in svc.hosts
             end) do
          nil ->
            {:error, {:unit_not_declared, server, unit}}

          svc ->
            if svc.agent_restartable,
              do: {:ok, svc},
              else: {:error, {:agent_restart_refused, svc.name}}
        end

      _ ->
        {:error, :registry_unavailable}
    end
  end

  defp rate_ok?(svc, server, unit) do
    since = DateTime.shift(DateTime.utc_now(), hour: -1)

    case AgentActionProposal
         |> Ash.Query.filter(tool_name == "restart_managed_unit" and executed_at >= ^since)
         |> Ash.read(authorize?: false) do
      {:ok, proposals} ->
        count =
          Enum.count(proposals, fn p ->
            args = p.tool_args || %{}
            Map.get(args, "server") == server and Map.get(args, "unit") == unit
          end)

        if count >= svc.max_restarts_per_hour,
          do: {:error, {:restart_rate_exceeded, unit, count, svc.max_restarts_per_hour}},
          else: :ok

      {:error, _} ->
        # Fail closed: if the ledger cannot be read, neither can the cap.
        {:error, :restart_rate_unavailable}
    end
  rescue
    _ -> {:error, :restart_rate_unavailable}
  end

  defp do_managed_restart(server, unit, %{restart_mode: :stop_start}) do
    base = base_name(unit)

    with :ok <- rpc(server, Fusebox.Systemd, :action, [:stop, base]),
         :ok <- rpc(server, Fusebox.Systemd, :action, [:start, base]),
         :ok <- verify_active(server, unit) do
      :ok
    else
      {:error, reason} -> {:error, {:stop_start_failed, server, unit, reason}}
      other -> {:error, {:stop_start_failed, server, unit, other}}
    end
  end

  defp do_managed_restart(server, unit, _svc) do
    with :ok <- do_restart(server, unit) do
      verify_active(server, unit)
    end
  end

  # --- guards (all inside the lease) ---------------------------------------

  defp guarded_restart(server, unit) do
    with {:ok, plan} <- current_plan(server),
         :ok <- restart_actionable(plan, unit),
         :ok <- unit_owed(plan, unit),
         :ok <- unit_advertised(server, unit),
         :ok <- do_restart(server, unit),
         :ok <- verify_active(server, unit) do
      {:ok,
       "restarted #{unit} on #{server}; systemctl is-active confirms active " <>
         "(verified against systemd directly, not the pumped fact)"}
    end
  end

  # B-2556: a unit needrestart does NOT owe, restarted because a linked open
  # situation or alert names it on this host. Replaces fence 2 (owed) with the
  # link re-check; every other fence stands. A blocked plan still refuses, a
  # denylisted unit refuses even with an approval, and the host must still
  # advertise the unit. The approval itself is a human's (never AutoApprove).
  defp guarded_incident_restart(server, unit, link) do
    with {:ok, plan} <- current_plan(server),
         :ok <- not_blocked(plan),
         :ok <- not_denylisted(unit),
         :ok <- IncidentLink.check(link, server, unit),
         :ok <- unit_advertised(server, unit),
         :ok <- do_restart(server, unit),
         :ok <- verify_active(server, unit) do
      {:ok,
       "incident restart of #{unit} on #{server} (linked #{link_label(link)}, still open); " <>
         "systemctl is-active confirms active"}
    end
  end

  defp not_blocked(%{"blockers" => [_ | _] = blockers}),
    do: {:error, {:plan_blocked, Enum.map(blockers, & &1["blocker"])}}

  defp not_blocked(_plan), do: :ok

  defp not_denylisted(unit) do
    if UnitRestart.denied?(unit), do: {:error, {:unit_denylisted, unit}}, else: :ok
  end

  defp link_label(%{"situation_id" => id}) when is_binary(id), do: "situation #{id}"
  defp link_label(%{"alert_id" => id}) when is_binary(id), do: "alert #{id}"
  defp link_label(_), do: "nothing"

  # The precondition re-check: the plan is computed from LIVE facts at dispatch
  # time. Approving a proposal approves the ACTION CLASS on a host; whether the
  # action is still owed and still safe is decided here, at the last moment.
  defp current_plan(server) do
    {hosts, fleet} = observe_fun().()

    case Enum.find(hosts, &(&1.server == server)) do
      nil -> {:error, {:unknown_server, server}}
      host -> {:ok, Planner.plan(host, fleet)}
    end
  end

  # B-2498: a restart against a plan with NO `restart_units` step means
  # needrestart owes nothing on this host right now: the unit is not owed.
  # Say so (`unit_not_owed`, owed = []) rather than `no_rung`, which read as a
  # dispatch failure for what is the designed "moot" outcome. A blocked plan
  # still reports as blocked.
  defp restart_actionable(%{"blockers" => [_ | _]} = plan, _unit), do: plan_actionable(plan, "restart_units")

  defp restart_actionable(plan, unit) do
    if Enum.any?(plan["steps"] || [], &(&1["action"] == "restart_units")),
      do: plan_actionable(plan, "restart_units"),
      else: {:error, {:unit_not_owed, unit, []}}
  end

  defp plan_actionable(%{"actionable" => true} = plan, rung) do
    if Enum.any?(plan["steps"], &(&1["action"] == rung)) do
      :ok
    else
      {:error, {:no_rung, rung, plan["rung"]}}
    end
  end

  defp plan_actionable(%{"blockers" => blockers}, _rung) when blockers != [] do
    {:error, {:plan_blocked, Enum.map(blockers, & &1["blocker"])}}
  end

  # Not actionable and NOT blocked: the host owes nothing (converged) — the
  # honest refusal is that the rung is absent, not that the plan is blocked.
  defp plan_actionable(plan, rung) do
    {:error, {:no_rung, rung, plan["rung"]}}
  end

  defp unit_owed(plan, unit) do
    owed =
      plan["steps"]
      |> Enum.find(&(&1["action"] == "restart_units"))
      |> case do
        nil -> []
        step -> step["units"] || []
      end

    if unit in owed do
      :ok
    else
      {:error, {:unit_not_owed, unit, owed}}
    end
  end

  # Ask the host what it will drive — never mirror fusebox's list in ops_center
  # source (B-850), and never trust the fusebox list over sudo's answer
  # (B-1049): allowed_services/0 IS the intersection of the two.
  defp unit_advertised(server, unit) do
    base = base_name(unit)

    if base in never_restart() do
      {:error, {:unit_never_restarted, unit, server}}
    else
      host_advertises(server, unit, base)
    end
  end

  @doc """
  Units this path refuses by name, whatever the host advertises. patroni is
  owned by `Convergers.PatroniMember` (B-768/B-2525), which only restarts a
  member the voters no longer list; a maintenance restart cannot know whether
  the host it bounces is the leader. Public so the B-2525 fence test can read it.
  """
  @spec never_restart() :: [String.t()]
  def never_restart, do: ~w(patroni)

  defp host_advertises(server, unit, base) do
    case rpc(server, Fusebox.Systemd, :allowed_services, []) do
      list when is_list(list) ->
        if base in list do
          :ok
        else
          {:error, {:unit_not_advertised, unit, server, list}}
        end

      other ->
        {:error, {:allow_list_unreadable, server, other}}
    end
  end

  defp do_restart(server, unit) do
    Logger.info("Maintenance: approved restart of #{unit} on #{server}")

    case rpc(server, Fusebox.Systemd, :action, [:restart, base_name(unit)]) do
      :ok ->
        :ok

      # SelfRestartGuard / the B-099 load gate answering busy is a DEFER: the
      # proposal stays truthful about doing nothing, and a fresh proposal can
      # retry when the host subsides.
      {:error, {:host_busy, _info}} ->
        {:error, {:host_busy_defer, server, unit}}

      other ->
        {:error, {:restart_failed, server, unit, other}}
    end
  end

  # Verify by asking systemd, now. For fusebox.service the node we are asking
  # is the one that just restarted — `badrpc` during the window is expected,
  # not a failure, and polling outlasts it.
  defp verify_active(server, unit) do
    deadline = System.monotonic_time(:millisecond) + verify_timeout_ms()
    poll_active(server, unit, deadline)
  end

  # Config-overridable so the timeout path is testable without a 2-minute test;
  # the production value is the module attribute.
  defp verify_timeout_ms, do: Application.get_env(:ops_center, :maintenance_verify_timeout_ms, @verify_timeout_ms)

  defp poll_active(server, unit, deadline) do
    case rpc(server, Fusebox.Systemd, :action, [:is_active, base_name(unit)]) do
      {:ok, :active} ->
        :ok

      _other ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@verify_poll_ms)
          poll_active(server, unit, deadline)
        else
          {:error, {:verify_timeout, server, unit, verify_timeout_ms()}}
        end
    end
  end

  @doc """
  B-1571 (slice 3): apply a bounded package update on `server`.

  `packages` is an explicit list of `"name"` / `"name=version"` specs from the
  approved proposal (the alert's `fixed_version` maps to a pin). There is NO
  blanket-upgrade entry point: an empty list is refused here, and fusebox
  runs `apt-get install --only-upgrade`, which can move an installed package
  to its candidate but can never install something new.

  With `dry_run: true` the lease is skipped and fusebox only simulates
  (`apt-get -s`) — what WOULD change, with nothing changed and nothing
  snapshotted. The simulation still recomputes the plan, so a dry run against
  a host with nothing owed is a refusal, not an empty success.

  The real run holds the same fleet lease as a unit restart, recomputes the
  plan, requires the `apply_updates` rung to be present, and lets fusebox
  take its `@pre-apt-*` ZFS snapshot of the OS datasets BEFORE apt runs. The
  outcome carries the snapshot names — the rollback anchor (boot-time clone,
  never a live `zfs rollback` of `/`) — and the before/after versions
  dpkg-query reports.
  """
  @spec apply_updates(String.t(), [String.t()], keyword()) :: {:ok, String.t()} | {:error, term()}
  def apply_updates(server, packages, opts \\ []) when is_binary(server) and is_list(packages) do
    if Keyword.get(opts, :dry_run, false) do
      with {:ok, plan} <- current_plan(server),
           :ok <- has_fusebox_executor(plan),
           :ok <- plan_has_apply_updates(plan),
           :ok <- packages_bounded(packages) do
        do_simulate(server, packages)
      end
    else
      with_fleet_lease("apply_updates", opts, fn ->
        case guarded_apply(server, packages) do
          {:ok, outcome} -> {:ok, outcome}
          {:error, reason} -> {:error, {:dispatch_refused, reason}}
        end
      end)
    end
  end

  @doc """
  B-1539 slice 4 / 4b — the `reboot_host` rung. `dry_run: true` recomputes the
  plan from live facts, runs every precondition and reports what it WOULD do.
  A live reboot runs only with `REBOOT_RUNG_MODE=authoritative` (default:
  refused with `:reboot_actuation_disabled`): the same preconditions, the fleet
  lease held through boot + recovery, `Fusebox.HostReboot.schedule/0` (the
  exact-argv sudoers grant, 60 s out), then `RebootVerify` releases the lease
  once the host proves it rebooted (new boot_id) and its replicas are back.

  Both paths refuse, naming the reason, when:

    * the recomputed plan has no `reboot_host` step, or is blocked;
    * the host holds the Patroni LEADER — the human switchover comes first
      (a prerequisite surfaced as data, never performed by the agent);
    * the host is sole home to projects (`single_homed_services`) not listed in
      `accept_downtime` — a ~14 min outage must be accepted by name;
    * the plan names human prerequisites and `prerequisites_attested` is not
      true — the approver attests they ran (the nftables role; config review).
  """
  @spec reboot_host(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def reboot_host(server, opts \\ []) when is_binary(server) do
    cond do
      Keyword.get(opts, :dry_run, false) ->
        with {:ok, plan} <- reboot_preconditions(server, opts) do
          {:ok, reboot_dry_run_outcome(server, plan)}
        end

      reboot_mode() != :authoritative ->
        {:error, :reboot_actuation_disabled}

      true ->
        actuate_reboot(server, opts)
    end
  end

  defp reboot_preconditions(server, opts) do
    with {:ok, plan} <- current_plan(server),
         :ok <- plan_has_step(plan, "reboot_host"),
         :ok <- plan_actionable(plan, "reboot_host"),
         :ok <- not_leader(plan),
         :ok <- downtime_accepted(plan, Keyword.get(opts, :accept_downtime, [])),
         :ok <- prerequisites_attested(plan, Keyword.get(opts, :prerequisites_attested, false)) do
      {:ok, plan}
    end
  end

  @doc """
  Slice 4b's gate: `:authoritative` lets an approved, non-dry-run reboot_host
  proposal actually reboot a host; anything else (the default) refuses with
  `:reboot_actuation_disabled`. Env `REBOOT_RUNG_MODE`.
  """
  def reboot_mode, do: Application.get_env(:ops_center, :reboot_rung_mode, :dry_run_only)

  # Slice 4b: the SAME preconditions as the dry run, then the fleet lease held
  # for the whole reboot + recovery (not just the RPC), then Fusebox.HostReboot
  # schedules the reboot 60 s out and returns the pre-reboot boot_id. The lease
  # is released by verify_reboot/1 only once the host PROVES it rebooted (new
  # boot_id) and its replicas heartbeat again; a reboot that never proves itself
  # keeps the lease until its TTL, so no other host enters maintenance meanwhile.
  defp actuate_reboot(server, opts) do
    holder =
      Keyword.get(opts, :holder) || "reboot/#{server}/#{System.unique_integer([:positive])}"

    with {:ok, plan} <- reboot_preconditions(server, opts),
         :ok <- acquire_fleet_lease(holder, "reboot_host", @reboot_lease_ttl_seconds) do
      case rpc(server, Fusebox.HostReboot, :schedule, []) do
        {:ok, %{boot_id: boot_id} = facts} ->
          expected = get_in(plan, ["pending", "kernel_installed"])
          scheduled_at = DateTime.utc_now()

          enqueue = Keyword.get(opts, :enqueue_verify, &enqueue_reboot_verify/1)

          enqueue.(%{
            "server" => server,
            "holder" => holder,
            "prior_boot_id" => boot_id,
            "expected_kernel" => expected,
            "scheduled_at" => DateTime.to_iso8601(scheduled_at)
          })

          Logger.warning(
            "Maintenance: REBOOT of #{server} scheduled (#{facts[:delay_s]}s; boot_id #{boot_id}; lease #{holder})"
          )

          {:ok,
           "reboot of #{server} scheduled in #{facts[:delay_s] || 60}s (running #{facts[:kernel_release]}, " <>
             "expect #{expected || "?"}; pre-reboot boot_id #{boot_id}). The fleet lease is held until " <>
             "RebootVerify proves the host is back (new boot_id + replicas heartbeating)."}

        other ->
          release_fleet_lease(holder)
          {:error, {:reboot_schedule_failed, server, other}}
      end
    end
  end

  defp enqueue_reboot_verify(args) do
    args
    |> OpsCenter.Maintenance.RebootVerify.new(schedule_in: 90)
    |> Oban.insert()
  end

  @doc """
  One verification step for a scheduled reboot. Returns `:verified`,
  `{:failed, reason}` or `:pending`. On `:verified` (and on a kernel mismatch
  after a real reboot) the fleet lease is released; on `{:failed, _}` it is
  kept until its TTL so the fleet stays out of maintenance while a human looks.
  """
  @spec verify_reboot(map(), DateTime.t()) :: :verified | :pending | {:failed, term()}
  def verify_reboot(args, now \\ DateTime.utc_now()) do
    {:ok, scheduled_at, _} = DateTime.from_iso8601(args["scheduled_at"])
    server = args["server"]

    facts =
      case rpc(server, Fusebox.HostReboot, :boot_facts, []) do
        {:ok, f} -> f
        _ -> nil
      end

    rebooted? = is_map(facts) and facts[:boot_id] != args["prior_boot_id"]

    cond do
      rebooted? and replicas_back?(server, DateTime.shift(scheduled_at, minute: 1)) ->
        release_fleet_lease(args["holder"])
        kernel = facts[:kernel_release]

        if kernel_matches?(kernel, args["expected_kernel"]) do
          Logger.info("Maintenance: REBOOT of #{server} VERIFIED (kernel #{kernel}, replicas back)")

          :verified
        else
          Logger.error(
            "Maintenance: #{server} rebooted but runs #{kernel}, expected #{args["expected_kernel"]} — " <>
              "the kernel was not activated (check the bootloader default)"
          )

          {:failed, {:kernel_mismatch, kernel, args["expected_kernel"]}}
        end

      DateTime.diff(now, scheduled_at) > @reboot_verify_deadline_s ->
        Logger.error(
          "Maintenance: REBOOT of #{server} NOT VERIFIED after #{@reboot_verify_deadline_s}s " <>
            "(rebooted=#{rebooted?}); fleet lease kept until its TTL"
        )

        {:failed, if(rebooted?, do: :replicas_not_back, else: :no_new_boot_id)}

      true ->
        :pending
    end
  end

  defp kernel_matches?(_running, nil), do: true

  defp kernel_matches?(running, expected) when is_binary(running) and is_binary(expected),
    do: String.contains?(running, expected) or String.contains?(expected, running)

  defp kernel_matches?(_, _), do: false

  # Every replica row on the host heartbeats healthy AFTER the reboot.
  defp replicas_back?(server, since) do
    case Repo.query(
           """
           SELECT count(*) FILTER (WHERE rs.health <> 'ok' OR rs.last_heartbeat_at IS NULL OR rs.last_heartbeat_at < $2),
                  count(*)
           FROM replica_states rs JOIN servers s ON s.id = rs.server_id
           WHERE s.name = $1
           """,
           [server, since]
         ) do
      {:ok, %{rows: [[0, _]]}} -> true
      _ -> false
    end
  end

  defp plan_has_step(%{"steps" => steps} = plan, action) do
    if Enum.any?(steps || [], &(&1["action"] == action)),
      do: :ok,
      else: {:error, {:no_step, action, plan["rung"]}}
  end

  defp plan_has_step(plan, action), do: {:error, {:no_step, action, plan["rung"]}}

  defp not_leader(plan) do
    if Enum.any?(plan["cautions"] || [], &(&1["caution"] == "patroni_leader")),
      do: {:error, :patroni_leader_switchover_first},
      else: :ok
  end

  defp downtime_accepted(plan, accepted) do
    sole =
      Enum.flat_map(plan["cautions"] || [], fn
        %{"caution" => "single_homed_services", "projects" => ps} -> ps
        _ -> []
      end)

    case sole -- List.wrap(accepted) do
      [] -> :ok
      missing -> {:error, {:single_homed_downtime_not_accepted, missing}}
    end
  end

  defp prerequisites_attested(plan, attested) do
    case plan["human_prerequisites"] || [] do
      [] -> :ok
      _ when attested == true -> :ok
      prereqs -> {:error, {:human_prerequisites_not_attested, Enum.map(prereqs, & &1["action"])}}
    end
  end

  defp reboot_dry_run_outcome(server, plan) do
    step = Enum.find(plan["steps"] || [], &(&1["action"] == "reboot_host")) || %{}

    cautions =
      plan["cautions"]
      |> List.wrap()
      |> Enum.map_join(", ", & &1["caution"])

    "dry run on #{server}: WOULD reboot — #{step["detail"]}" <>
      if(cautions == "", do: "", else: " Cautions: #{cautions}.") <>
      " Preconditions pass. Dry run: nothing was done."
  end

  defp guarded_apply(server, packages) do
    with {:ok, plan} <- current_plan(server),
         :ok <- plan_actionable(plan, "apply_updates"),
         :ok <- packages_bounded(packages),
         {:ok, outcome} <- do_apply(server, packages) do
      {:ok, format_apply_outcome(server, packages, outcome)}
    end
  end

  # A dry run deliberately ignores most blockers (it changes nothing), but it
  # still RPCs the host's fusebox: on a host without one it can only fail
  # `:nodedown` (the db voter, 2026-10-07). Refuse it with the reason instead.
  defp has_fusebox_executor(%{"blockers" => blockers}) when is_list(blockers) do
    if Enum.any?(blockers, &(&1["blocker"] == "no_fusebox_executor")),
      do: {:error, :no_fusebox_executor},
      else: :ok
  end

  defp has_fusebox_executor(_plan), do: :ok

  defp plan_has_apply_updates(%{"steps" => steps} = plan) do
    if Enum.any?(steps, &(&1["action"] == "apply_updates")) do
      :ok
    else
      {:error, {:no_apply_updates_rung, plan["rung"]}}
    end
  end

  defp packages_bounded([]), do: {:error, :empty_package_list}

  defp packages_bounded(packages) when length(packages) > @max_packages do
    {:error, {:too_many_packages, length(packages), @max_packages}}
  end

  defp packages_bounded(packages) do
    if Enum.all?(packages, &is_binary/1) do
      :ok
    else
      {:error, :non_binary_package_spec}
    end
  end

  defp do_simulate(server, packages) do
    case rpc(server, Fusebox.HostUpdates, :simulate, [packages]) do
      {:ok, changes} when is_list(changes) ->
        summary =
          Enum.map_join(changes, ", ", fn c ->
            "#{c["name"] || c[:name]} #{c["from"] || c[:from]} → #{c["to"] || c[:to]}"
          end)

        {:ok,
         "dry run on #{server}: #{length(changes)} package(s) would change" <>
           if(summary == "", do: "", else: " — #{summary}")}

      other ->
        {:error, {:simulate_failed, server, other}}
    end
  end

  defp do_apply(server, packages) do
    tag =
      "b1571-" <>
        (DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(:basic))

    Logger.info("Maintenance: approved package update on #{server}: #{Enum.join(packages, " ")}")

    case rpc(
           server,
           Fusebox.HostUpdates,
           :apply,
           [packages, [snapshot_tag: tag]],
           @apt_rpc_timeout_ms
         ) do
      {:ok, outcome} when is_map(outcome) ->
        {:ok, outcome}

      # unattended-upgrades or a human's apt holding the lock is a defer-
      # conditions refusal, not a failure: nothing ran, a fresh proposal can
      # retry once the lock clears.
      {:error, :dpkg_locked} ->
        {:error, {:dpkg_locked, server}}

      other ->
        {:error, {:apply_failed, server, other}}
    end
  end

  defp format_apply_outcome(server, packages, outcome) do
    snapshots = outcome[:snapshots] || outcome["snapshots"] || []
    before_v = outcome[:before] || outcome["before"] || []
    after_v = outcome[:after] || outcome["after"] || []

    changed =
      before_v
      |> Enum.zip_with(after_v, fn {n, b}, {_, a} ->
        if b == a, do: nil, else: "#{n} #{b} → #{a}"
      end)
      |> Enum.reject(&is_nil/1)

    "applied #{length(packages)} package spec(s) on #{server}: " <>
      "#{length(changed)} changed" <>
      if(changed == [], do: "", else: " (#{Enum.join(changed, ", ")})") <>
      "; rollback anchor(s): #{Enum.join(snapshots, ", ")}" <>
      " (boot-time clone-and-boot revert, NOT a live zfs rollback of /)"
  end

  # --- the lease ------------------------------------------------------------
  # B-1582: a ROW with a TTL, not a transaction-scoped advisory lock. The old
  # `pg_try_advisory_xact_lock` held its DB checkout for the whole precondition
  # → RPC → verify span, and DBConnection reaps any checkout older than its
  # 15 s timeout: the transaction died mid-apply, the lock released while apt
  # still ran on the host, and the proposal recorded a false failure (the
  # B-1571 real apply, proposal 3d569e51). Here acquire/steal/release are
  # single committed statements — no connection is held across the RPC — and a
  # crashed dispatcher's lease expires instead of fencing the fleet forever.

  defp with_fleet_lease(operation, opts, fun) do
    holder = Keyword.get(opts, :holder) || "#{node()}/#{System.unique_integer([:positive])}"

    case acquire_fleet_lease(holder, operation) do
      :ok ->
        try do
          fun.()
        after
          release_fleet_lease(holder)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Atomic steal-if-expired: the INSERT wins on an empty row, the UPDATE wins
  # only when the existing lease has expired. Anything else means another
  # dispatch holds the fleet right now.
  defp acquire_fleet_lease(holder, operation, ttl_s \\ @lease_ttl_seconds) do
    now = DateTime.utc_now()
    expires_at = DateTime.shift(now, second: ttl_s)

    case Repo.query(
           """
           INSERT INTO maintenance_leases (name, holder, operation, acquired_at, expires_at)
           VALUES ($1, $2, $3, $4, $5)
           ON CONFLICT (name) DO UPDATE
             SET holder = EXCLUDED.holder,
                 operation = EXCLUDED.operation,
                 acquired_at = EXCLUDED.acquired_at,
                 expires_at = EXCLUDED.expires_at
             WHERE maintenance_leases.expires_at < now()
           RETURNING holder
           """,
           [@lease_name, holder, operation, now, expires_at]
         ) do
      {:ok, %{num_rows: 1}} ->
        :ok

      {:ok, %{num_rows: 0}} ->
        {:error, :maintenance_in_progress}

      {:error, reason} ->
        {:error, {:lease_unavailable, reason}}
    end
  end

  # Holder-scoped: a release can only ever drop OUR lease, never the lease of
  # a dispatch that legitimately took over after our TTL expired.
  defp release_fleet_lease(holder) do
    case Repo.query("DELETE FROM maintenance_leases WHERE name = $1 AND holder = $2", [
           @lease_name,
           holder
         ]) do
      {:ok, %{num_rows: 1}} ->
        :ok

      {:ok, %{num_rows: 0}} ->
        Logger.warning("Maintenance: fleet lease for #{holder} was already gone at release (expired and stolen?)")

        :ok

      {:error, reason} ->
        Logger.error("Maintenance: failed to release fleet lease for #{holder}: #{inspect(reason)}")

        :ok
    end
  end

  # --- seams -----------------------------------------------------------------

  defp rpc(server, module, function, args) do
    rpc(server, module, function, args, @rpc_timeout_ms)
  end

  defp rpc(server, module, function, args, timeout_ms) do
    rpc_fun().(Topology.fusebox_node(server), module, function, args, timeout_ms)
  end

  defp rpc_fun do
    Application.get_env(:ops_center, :maintenance_fusebox_rpc_override) ||
      (&FirecrackerManager.fusebox_rpc/5)
  end

  defp observe_fun do
    Application.get_env(:ops_center, :maintenance_observe_override) ||
      (&MaintenancePlan.observe/0)
  end

  # fusebox's allow-list is suffix-less; host facts carry the .service suffix.
  defp base_name(name), do: String.replace_suffix(name, ".service", "")
end
