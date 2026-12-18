defmodule OpsCenter.ControlPlane.Convergers.DiskPressure do
  @moduledoc """
  B-656: the LAST-RESORT VM-rootfs disk-pressure backstop (manifest §2.12 / §3.8,
  on the B-628 seam). The app-side `ParquetReclaimSweeper` prevents the common
  fill and reclaims harder under pressure; this Converger handles the case the app
  CANNOT self-resolve — the rootfs stays critical because the disk is full of
  something the reaper can't free, or it can't flush to S3.

  ## The one invariant

  A VM is recycled ONLY when it provably holds nothing that would be lost — a
  fresh-rootfs recycle must never destroy un-durable data. That is not "is the
  disk full?" (a blunt signal a host daemon can see) but "is everything on this
  rootfs already durable elsewhere?" — a question only the app can answer. So a
  recycle divergence is emitted only when the app reports `undurable_bytes == 0`
  (B-656 heartbeat signal): zero staged bytes not yet in S3. A pressured VM that
  reports un-durable bytes (or reports nothing) is surfaced + logged but NEVER
  auto-recycled — the existing `VmDiskPressure` alert pages a human instead. The
  un-flushable case is exactly when a recycle is most destructive, so it is the
  case we categorically refuse to automate.

  ## The loop (§3.8)

  * OBSERVE — `ReplicaState` (the B-190 pumped `disk_used/total_mb` + the B-656
    `undurable_bytes`) + `Server` status. Cheap DB read.
  * DIAGNOSE — a replica is a recycle target iff it is FRESH, present (`health
    :ok`), at/above `#{92}%` rootfs, reports `undurable_bytes == 0`, has a healthy
    same-placement peer on a non-draining server (never recycle the last serving
    replica — reuses `Vacate.has_healthy_peer?/5`), and is not itself on a draining
    host (Vacate owns those). Every pressured VM is logged; only the safe ones
    become divergences.
  * CONVERGE — reuse the Reconciler's idempotent reap primitive
    (`Actuators.Fusebox.swap_reap` → `stop_vm_for_version`); the Reconciler then
    cold-starts the still-wanted placement on a fresh rootfs. No bespoke stop.
  * VERIFY — re-observe; the recycle took once the replica is gone/down or its
    rootfs has dropped back below critical (may lag one pump cycle).

  ## Safety

  Gated by `:disk_pressure_converger_mode` (`:disabled | :shadow | :authoritative`),
  default `:shadow`: surface + LOG the would-recycle set and the pressured-but-
  un-flushable (would-page) set, act on nothing. The shadow log is exactly how you
  confirm the `undurable_bytes == 0` verdict is trustworthy — that it only ever
  names VMs whose data is genuinely all in S3 — before flipping to `:authoritative`.
  Recycle at `#{92}%` sits ABOVE the reaper's `80%` aggressive-reclaim and the
  `90%` alert, so it fires only once the app has demonstrably failed to self-heal.
  """

  @behaviour OpsCenter.ControlPlane.Converger

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.Convergers.Vacate
  alias OpsCenter.ControlPlane.Reconciler.Actuators
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server

  require Ash.Query
  require Logger

  # Recycle only ABOVE the reaper's aggressive-reclaim (80%) and the alert (90%),
  # so a recycle means the app demonstrably could not free space.
  @critical_pct 92
  # A replica whose heartbeat is older than this is stale — never act on it.
  @stale_after_seconds 180

  @impl true
  def name, do: :disk_pressure

  @impl true
  def interval_ms, do: to_timeout(minute: 5)

  @impl true
  def rate_limit_ms, do: to_timeout(minute: 15)

  @impl true
  def mode, do: Application.get_env(:ops_center, :disk_pressure_converger_mode, :shadow)

  @impl true
  def divergence_key(%{project_id: p, server_id: s, placement_name: pl}), do: {:disk_pressure, p, s, pl}

  @impl true
  def observe do
    with {:ok, replicas} <- SafeRead.read(ReplicaState, authorize?: false),
         {:ok, servers} <- SafeRead.read(Server, authorize?: false) do
      draining_ids = for s <- servers, s.status == :draining, into: MapSet.new(), do: s.id

      {:ok,
       %{
         replicas: replicas,
         draining_ids: draining_ids,
         server_names: Map.new(servers, &{&1.id, &1.name})
       }}
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def diagnose(%{replicas: replicas, draining_ids: draining_ids, server_names: names}) do
    pressured = Enum.filter(replicas, &pressured?/1)

    Enum.each(pressured, fn r ->
      log_pressured(r, recycle_safe?(r, replicas, draining_ids), names)
    end)

    for r <- pressured, recycle_safe?(r, replicas, draining_ids) do
      %{
        project_id: r.project_id,
        server_id: r.server_id,
        server_name: Map.get(names, r.server_id),
        placement_name: r.placement_name,
        hash: r.observed_version,
        disk_pct: round(ReplicaState.disk_pct(r) || 0),
        reason: :disk_pressure_recycle
      }
    end
  end

  @impl true
  def converge(%{project_id: p, server_id: s, placement_name: pl, hash: hash}) do
    Logger.warning(
      "DiskPressure converger: recycling disk-full flush-safe VM project_id=#{p} server_id=#{s} " <>
        "placement=#{pl} hash=#{short(hash)} (undurable_bytes=0, healthy peer present)"
    )

    with {:ok, project} <- Ash.get(Project, p, authorize?: false),
         {:ok, server} <- Ash.get(Server, s, authorize?: false) do
      ctx = %{project: project, server: server, placement_name: pl}
      # Stop the VM; the Reconciler cold-starts the still-wanted placement fresh.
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
  def verify(%{project_id: p, server_id: s, placement_name: pl}) do
    # The recycle took once the old replica is gone/down or its rootfs dropped back
    # below critical. May lag one pump cycle — the divergence just re-checks then.
    case current_replica(p, s, pl) do
      nil ->
        :ok

      r ->
        if not present?(r) or below_critical?(r),
          do: :ok,
          else: {:error, {:still_pressured, round(ReplicaState.disk_pct(r) || 0)}}
    end
  rescue
    e -> {:error, e}
  end

  # ---- pure decision core (tested) ----

  @doc "Fresh, present, and at/above the critical rootfs threshold."
  @spec pressured?(map()) :: boolean()
  def pressured?(r), do: fresh?(r) and present?(r) and at_or_above_critical?(r)

  @doc """
  A pressured replica is a RECYCLE TARGET iff it is data-safe to reap: the app
  reports zero un-durable bytes, it has a healthy same-placement peer on a
  non-draining server (never the last serving replica), and it is not itself on a
  draining host (Vacate owns those). `undurable_bytes == nil` (no reporter) or
  `> 0` (un-flushed data present) is NOT safe → never a target.
  """
  @spec recycle_safe?(map(), [map()], MapSet.t()) :: boolean()
  def recycle_safe?(r, replicas, draining_ids) do
    pressured?(r) and flush_safe?(r) and
      not MapSet.member?(draining_ids, r.server_id) and
      Vacate.has_healthy_peer?(
        r.project_id,
        r.placement_name,
        r.server_id,
        replicas,
        draining_ids
      )
  end

  @doc "Data-safe to reap: the app confirmed everything staged is in S3."
  @spec flush_safe?(map()) :: boolean()
  def flush_safe?(%{undurable_bytes: 0}), do: true
  def flush_safe?(_), do: false

  defp present?(%{health: :ok}), do: true
  defp present?(_), do: false

  defp at_or_above_critical?(r) do
    case ReplicaState.disk_pct(r) do
      pct when is_number(pct) -> pct >= @critical_pct
      _ -> false
    end
  end

  defp below_critical?(r) do
    case ReplicaState.disk_pct(r) do
      pct when is_number(pct) -> pct < @critical_pct
      _ -> true
    end
  end

  defp fresh?(%{last_heartbeat_at: %DateTime{} = ts}),
    do: DateTime.diff(DateTime.utc_now(), ts, :second) < @stale_after_seconds

  defp fresh?(_), do: false

  # ---- impure shell ----

  defp log_pressured(r, safe?, names) do
    server = Map.get(names, r.server_id, r.server_id)
    pct = round(ReplicaState.disk_pct(r) || 0)

    if safe? do
      Logger.warning(
        "DiskPressure: #{r.project_id}/#{server} rootfs #{pct}% + undurable_bytes=0 " <>
          "→ RECYCLE-SAFE (flush verified, healthy peer)"
      )
    else
      Logger.warning(
        "DiskPressure: #{r.project_id}/#{server} rootfs #{pct}% but undurable_bytes=" <>
          "#{inspect(r.undurable_bytes)} → NOT recycle-safe (would lose un-flushed data / no peer) — page, do not reap"
      )
    end
  end

  defp current_replica(project_id, server_id, placement_name) do
    ReplicaState
    |> Ash.Query.filter(project_id == ^project_id and server_id == ^server_id and placement_name == ^placement_name)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [r | _]} -> r
      _ -> nil
    end
  end

  defp short(hash) when is_binary(hash), do: String.slice(hash, 0, 12)
  defp short(hash), do: inspect(hash)
end
