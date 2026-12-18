defmodule OpsCenter.ControlPlane.Convergers.Vacate do
  @moduledoc """
  B-639 inc3: the host-vacate ORCHESTRATION Converger (manifest §2.12 / §3.8, on
  the B-628 seam). inc1 (ops_center `host_draining?`) + inc2 (ops_center_runtime
  `HeartbeatSender`) give the per-VM primitive: mark a host `:draining` → every VM
  on it self-drains its heavy Oban queues → reports `drain_safe`. What was missing
  is the per-HOST rollup: *is the whole host quiesced and safe to reap/reboot?*
  This Converger is that rollup.

  ## What it observes and decides

  For each `Server` with `status == :draining`, it rolls up the `drain_safe` of the
  DRAIN-PARTICIPANT replicas on it — live replicas that actually report a
  `drain_safe` verdict (they run inc2). Live rows that never report one
  (`drain_safe == nil` — the `fusebox` host daemon on every host, or a pre-inc2
  tenant) are surfaced but do NOT block readiness; otherwise fusebox's perpetually-
  nil replica would keep every host from ever vacating (the 2026-07-19 soak finding).
  A host is **vacate-ready** when every participant reports `drain_safe` (or there
  are none). It surfaces that readiness (the operator-facing "server6: 1/2 quiesced,
  waiting on [ingest]" → "server6: VACATE-READY" signal inc1/inc2 don't provide) and
  names the redundancy-safe reap targets.

  ## Why the reap is gated on B-629 (and the interlock that makes it safe anyway)

  Placement today does NOT consider `Server.status` — `replica_servers` is a pure
  function of topology/composition, unaware of draining. So reaping a drained VM
  whose placement the intent still wants would just make the Reconciler cold-start
  it again → churn. The coherent reap needs the draining server removed from the
  affected intents' `replica_servers` first (B-629 / the `:unplace` precondition,
  `reconciler.ex` "not in intent.replica_servers … draining + removing").

  So `converge/1` reaps a target ONLY when its server is already OUT of the
  project's `replica_servers` — the exact `:unplace` precondition. Until B-629
  removes draining servers from placement, that interlock holds and the authoritative
  path is a safe no-op-with-log; the moment B-629 lands it opens with no code change
  here. Reap reuses the Reconciler's own idempotent primitive
  (`Actuators.Fusebox.swap_reap` → `stop_vm_for_version`), never a bespoke stop.

  The actual *move* (re-place the reaped VM on another host) stays the scheduler's
  job (B-405, deliberately last) — this Converger closes the observe/rollup/readiness
  gap, not the scheduler.

  ## Safety

  Gated by `:vacate_converger_mode` (`:disabled | :shadow | :authoritative`),
  default `:shadow`: surface + log the vacate-readiness and the would-reap set, act
  on nothing — so the shadow log is validated to only ever name genuinely-quiesced,
  redundancy-safe hosts before graduation. A reap target is emitted only when the
  project still has a healthy serving peer on a NON-draining server, so vacating a
  host can never remove the last serving replica. `verify/1` re-checks kernel truth
  (§3.8 — never assume the reap took).
  """

  @behaviour OpsCenter.ControlPlane.Converger

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.Reconciler.Actuators
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Fleet.FuseboxNodes
  alias OpsCenter.RunningVms

  require Logger

  # Health values that mean the VM is still PRESENT and must quiesce before the
  # host is vacate-ready. `:down` = already gone (drained by death); it neither
  # blocks readiness nor is a reap target. `:unknown`/`:divergent` are ambiguous —
  # treated as still-present (block readiness), never silently ignored.
  @present_health [:ok, :degraded, :unknown, :divergent]

  @impl true
  def name, do: :vacate

  @impl true
  def interval_ms, do: to_timeout(second: 15)

  @impl true
  def rate_limit_ms, do: to_timeout(second: 30)

  @impl true
  def mode, do: Application.get_env(:ops_center, :vacate_converger_mode, :shadow)

  @impl true
  def divergence_key(%{server_id: s, project_id: p, placement_name: pl}), do: {:vacate, s, p, pl}

  @impl true
  def observe do
    with {:ok, servers} <- SafeRead.read(Server, authorize?: false),
         {:ok, replicas} <- SafeRead.read(ReplicaState, authorize?: false),
         {:ok, intents} <- SafeRead.read(ProjectIntent, authorize?: false) do
      draining_ids = for s <- servers, s.status == :draining, into: MapSet.new(), do: s.id

      {:ok,
       %{
         servers: servers,
         draining_ids: draining_ids,
         replicas: replicas,
         server_names: Map.new(servers, &{&1.id, &1.name}),
         server_status: Map.new(servers, &{&1.id, &1.status}),
         # project_id => MapSet of server_ids the intent still wants a replica on
         # (the :unplace interlock — a reap is coherent only once the draining
         # server has been removed from here, i.e. B-629).
         wanted: Map.new(intents, &{&1.project_id, MapSet.new(&1.replica_servers || [])})
       }}
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def diagnose(%{draining_ids: draining_ids} = observed) do
    if MapSet.size(draining_ids) == 0 do
      []
    else
      rollups = rollups(observed)
      log_progress(rollups, observed.server_names)

      # A vacate-ready host with no pending VMs is the surfaced divergence; its
      # reap_targets (redundancy-safe) are what converge/1 acts on. Emit one
      # divergence PER reap target so rate-limit + verify key per VM (a host that
      # is ready-but-empty still surfaces once, with no targets).
      for {server_id, r} <- rollups,
          r.ready?,
          target <- reap_divergences(server_id, r, observed) do
        target
      end
    end
  end

  @impl true
  def converge(%{project_id: p, server_id: s, placement_name: pl, hash: hash, wanted?: true}) do
    # Interlock (B-629): the server is STILL in the intent's replica_servers, so
    # reaping would just be recreated by the Reconciler → churn. Refuse; surface
    # that graduation is blocked on placement exclusion.
    Logger.info(
      "Vacate converger: #{short(hash)} on draining server_id=#{s} is vacate-ready but its " <>
        "placement is still wanted (project_id=#{p} placement=#{pl}) — reap deferred to B-629 " <>
        "(draining server not yet removed from replica_servers)"
    )

    :ok
  end

  def converge(%{project_id: p, server_id: s, placement_name: pl, hash: hash}) do
    Logger.warning(
      "Vacate converger: reaping vacated VM project_id=#{p} server_id=#{s} placement=#{pl} hash=#{short(hash)}"
    )

    with {:ok, project} <- Ash.get(Project, p, authorize?: false),
         {:ok, server} <- Ash.get(Server, s, authorize?: false) do
      ctx = %{project: project, server: server, placement_name: pl}
      # Reuse the Reconciler's own idempotent reap primitive (missing VM → :ok).
      # (the old `{:ok, _}` clause was unreachable: swap_reap returns bare :ok,
      # not a tuple — Elixir 1.20's type system flags it)
      case Actuators.Fusebox.swap_reap(ctx, hash) do
        :ok -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def verify(%{wanted?: true}), do: :ok

  def verify(%{server_id: s, hash: hash}) do
    # §3.8: confirm the reap TOOK — the VM hash must be gone from kernel truth on
    # that server. A scan we couldn't run leaves it open for the next tick.
    {covered, running} = observed_running()
    server_name = server_name_for(s)

    cond do
      is_nil(server_name) or not MapSet.member?(covered, server_name) ->
        {:error, :unverified_scan}

      vm_hash_present?(Map.get(running, server_name, []), hash) ->
        {:error, :still_running}

      true ->
        :ok
    end
  rescue
    e -> {:error, e}
  end

  # ---- pure decision core (tested) ----

  @doc """
  A replica is LIVE (present, must quiesce) iff its health is one of
  `#{inspect(@present_health)}` — i.e. not `:down` (already gone).
  """
  @spec live?(map()) :: boolean()
  def live?(%{health: h}), do: h in @present_health
  def live?(_), do: false

  @doc "A live replica is drained iff it reports `drain_safe == true`."
  @spec drained?(map()) :: boolean()
  def drained?(%{drain_safe: true}), do: true
  def drained?(_), do: false

  @doc """
  True iff the replica participates in host-drain — i.e. it runs the inc2 drain
  machinery and reports a `drain_safe` VERDICT (`true`/`false`). A replica that
  never reports one (`drain_safe == nil`) is NOT a participant: a bare-metal host
  daemon (`fusebox`, which runs on EVERY host) or a pre-inc2 tenant. Excluding
  non-participants is essential — otherwise fusebox's perpetually-nil replica keeps
  every host from ever reaching vacate-ready (the 2026-07-19 soak finding).
  """
  @spec participant?(map()) :: boolean()
  def participant?(%{drain_safe: v}), do: is_boolean(v)
  def participant?(_), do: false

  @doc """
  True iff `project_id` has a healthy peer OF THE SAME PLACEMENT on a DIFFERENT,
  non-draining server — the redundancy guard that keeps a vacate from removing the
  last instance of a placement. Placement-aware (2026-07-19): a project-level check
  wrongly treats a example_app `default`/web replica as a peer for the peerless
  `parse`/`build` placements. A peer counts only when it is the SAME placement,
  `health == :ok`, carries an `observed_version`, and its server is not draining.
  """
  @spec has_healthy_peer?(term(), term(), term(), [map()], MapSet.t()) :: boolean()
  def has_healthy_peer?(project_id, placement_name, draining_server_id, replicas, draining_ids) do
    Enum.any?(replicas, fn r ->
      r.project_id == project_id and r.placement_name == placement_name and
        r.server_id != draining_server_id and
        not MapSet.member?(draining_ids, r.server_id) and
        r.health == :ok and is_binary(r.observed_version)
    end)
  end

  @doc """
  Roll a single draining server's replicas up into
  `%{ready?, drained, pending, reapable, non_participants}`.

  Only DRAIN-PARTICIPANTS (live replicas that report a `drain_safe` verdict — see
  `participant?/1`) count toward readiness; live non-participants (fusebox and other
  nil-`drain_safe` rows) are surfaced separately in `non_participants` but never
  block the host, else no host running fusebox could ever vacate.

    * `pending`  — participants not yet `drain_safe` (still quiescing).
    * `drained`  — participants that are `drain_safe`.
    * `reapable` — the subset of `drained` with a healthy same-placement peer on a
      non-draining server (redundancy-safe to reap).
    * `non_participants` — live rows that don't run inc2 (infra / pre-inc2), for
      visibility.
    * `ready?`   — no pending participants (the drainable set is fully quiesced).
  """
  @spec rollup(term(), [map()], MapSet.t()) :: map()
  def rollup(server_id, replicas, draining_ids) do
    live = Enum.filter(replicas, &(&1.server_id == server_id and live?(&1)))
    {participants, non_participants} = Enum.split_with(live, &participant?/1)
    {drained, pending} = Enum.split_with(participants, &drained?/1)

    reapable =
      Enum.filter(drained, fn r ->
        has_healthy_peer?(r.project_id, r.placement_name, server_id, replicas, draining_ids)
      end)

    %{
      ready?: pending == [],
      drained: drained,
      pending: pending,
      reapable: reapable,
      non_participants: non_participants
    }
  end

  # ---- impure shell ----

  defp rollups(%{draining_ids: draining_ids, replicas: replicas}) do
    for server_id <- draining_ids, into: %{} do
      {server_id, rollup(server_id, replicas, draining_ids)}
    end
  end

  # One divergence per redundancy-safe reap target on a vacate-ready host. Carries
  # `wanted?` — whether the server is still in the project's replica_servers (the
  # B-629 interlock) so converge/1 refuses to reap a still-wanted placement.
  defp reap_divergences(server_id, %{reapable: reapable}, %{server_names: names, wanted: wanted}) do
    server_name = Map.get(names, server_id)

    for r <- reapable do
      %{
        server_id: server_id,
        server_name: server_name,
        project_id: r.project_id,
        placement_name: r.placement_name,
        hash: r.observed_version,
        reason: :vacate_reap,
        wanted?: MapSet.member?(Map.get(wanted, r.project_id, MapSet.new()), server_id)
      }
    end
  end

  # Operator-facing per-host progress every tick a host is draining — the rollup
  # inc1/inc2 don't surface. Kept to one concise line per draining host.
  defp log_progress(rollups, names) do
    for {server_id, r} <- rollups do
      name = Map.get(names, server_id, server_id)
      total = length(r.drained) + length(r.pending)
      excluded = length(r.non_participants)

      if r.ready? do
        Logger.info(
          "Vacate: server=#{name} VACATE-READY (#{length(r.drained)}/#{total} drain-participants quiesced, " <>
            "#{length(r.reapable)} redundancy-safe to reap, #{excluded} non-draining infra excluded)"
        )
      else
        pending_names = Enum.map_join(r.pending, ",", &(&1.placement_name || "default"))

        Logger.info(
          "Vacate: server=#{name} draining #{length(r.drained)}/#{total} participants quiesced, " <>
            "waiting on [#{pending_names}] (#{excluded} non-draining infra excluded)"
        )
      end
    end
  end

  defp server_name_for(server_id) do
    case Ash.get(Server, server_id, authorize?: false) do
      {:ok, s} -> s.name
      _ -> nil
    end
  end

  defp vm_hash_present?(vm_names, hash) when is_binary(hash) do
    h = String.slice(hash, 0, 12)
    Enum.any?(vm_names, fn n -> is_binary(n) and String.contains?(n, h) end)
  end

  defp vm_hash_present?(_, _), do: false

  # {covered_server_names, %{server_name => [vm_name]}} from kernel truth. A server
  # whose scan errored is excluded from `covered` so an unreachable host is never
  # misread as "empty" (fail-safe — mirrors SwapLedger.observed_running/0).
  defp observed_running do
    connected = MapSet.new(FuseboxNodes.connected(), fn {_node, s} -> s end)

    case RunningVms.gather() do
      %{error: nil, vms: vms} ->
        errored = vms |> Enum.filter(&Map.has_key?(&1, "error")) |> MapSet.new(& &1["server"])

        running =
          vms
          |> Enum.filter(&is_binary(&1["vm_name"]))
          |> Enum.group_by(& &1["server"], & &1["vm_name"])

        {MapSet.difference(connected, errored), running}

      _ ->
        {MapSet.new(), %{}}
    end
  rescue
    _ -> {MapSet.new(), %{}}
  end

  defp short(hash) when is_binary(hash), do: String.slice(hash, 0, 12)
  defp short(hash), do: inspect(hash)
end
