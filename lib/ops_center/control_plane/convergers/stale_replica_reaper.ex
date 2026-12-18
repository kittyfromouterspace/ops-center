defmodule OpsCenter.ControlPlane.Convergers.StaleReplicaReaper do
  @moduledoc """
  B-653: prune stale/orphan `ReplicaState` rows on a LIVE server — the missing
  sibling of `MeilisearchSyncCheck.prune_departed_replica_states/1` (which only
  reaps rows for servers that LEFT the fleet) and of `SwapLedger` (which reaps
  orphan swap_attempts, not replica rows). On the B-628 Converger seam.

  ## The gap this closes

  When a VM goes away, `HeartbeatWatchdog` degrades its `ReplicaState` to `:down`
  but NOTHING ever deletes it while its server is still in the fleet. The
  2026-07-19 shadow-soak found a build host carrying a example_app `default` row frozen at
  `health: :down`, `last_heartbeat_at` 2026-07-16, `observed_version` an old hash,
  with no backing VM (the perpetual "server6 down" entry, B-471/B-636). The
  reconciler keeps trying to reconcile that unreconcilable phantom, producing the
  `:degenerate` swap-attempt churn `SwapLedger` sweeps every few minutes forever
  (~1,400+ cycles over 3 days) but never cures. Deleting the orphan row is the cure.

  ## What it prunes — ALL of these must hold

    * `health == :down`,
    * `last_heartbeat_at` is `nil` or older than `@stale_hours` — a VM transiently
      down mid-swap has a RECENT last heartbeat, so the age gate never touches it;
      only a genuinely frozen ghost qualifies, AND
    * NO backing VM in fusebox kernel truth: no running VM on that server carries the
      row's `observed_version` hash, from a scan that actually COVERED the server (an
      unreachable/errored host never counts as "no VM" — fail-safe, mirrors
      `SwapLedger.observed_running/0`).

  A false delete is cheap — if a live replica were ever pruned, its next 10s
  heartbeat recreates the row — so the bar is evidence-of-orphan, not caution. But
  the three gates make a false positive practically impossible.

  ## Safety

  Gated by `:stale_replica_reaper_mode` (`:disabled | :shadow | :authoritative`),
  default `:shadow`: surface + log the would-prune set, delete nothing, so the
  shadow log is validated to name only genuine orphans before graduation. `verify/1`
  re-reads the row (§3.8 — never assume the delete took).
  """

  @behaviour OpsCenter.ControlPlane.Converger

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Fleet.FuseboxNodes
  alias OpsCenter.RunningVms

  require Logger

  # A :down row must be stale at least this long before it's a prune candidate —
  # far past any swap/boot window, so a VM briefly down mid-swap is never touched.
  @stale_hours 6

  @impl true
  def name, do: :stale_replica_reaper

  @impl true
  def interval_ms, do: to_timeout(minute: 2)

  @impl true
  def rate_limit_ms, do: to_timeout(minute: 2)

  @impl true
  def mode, do: Application.get_env(:ops_center, :stale_replica_reaper_mode, :shadow)

  @impl true
  def divergence_key(%{id: id}), do: {:stale_replica, id}

  @impl true
  def observe do
    with {:ok, replicas} <- SafeRead.read(ReplicaState, authorize?: false),
         {:ok, servers} <- SafeRead.read(Server, authorize?: false) do
      {:ok,
       %{
         replicas: replicas,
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
  def diagnose(%{replicas: replicas, server_names: server_names}) do
    now = DateTime.utc_now()
    down_stale = Enum.filter(replicas, &stale_down?(&1, now, @stale_hours))

    # Only reach for kernel truth when there's at least one down-stale candidate,
    # then keep only the ones with no backing VM on a COVERED server.
    if down_stale == [] do
      []
    else
      {covered, running} = observed_running()
      confirm_orphans(down_stale, server_names, covered, running)
    end
  end

  @doc """
  Pure kernel-truth gate: keep only the down-stale rows whose server was actually
  COVERED by the scan AND that have no backing VM there, and shape them into prune
  divergences. A server we couldn't scan (`covered` miss) is never assumed empty.
  """
  @spec confirm_orphans([map()], %{optional(term()) => String.t()}, MapSet.t(), %{
          optional(String.t()) => [String.t()]
        }) :: [map()]
  def confirm_orphans(down_stale, server_names, covered, running) do
    down_stale
    |> Enum.filter(fn r ->
      server_name = Map.get(server_names, r.server_id)

      not is_nil(server_name) and MapSet.member?(covered, server_name) and
        no_backing_vm?(r.observed_version, Map.get(running, server_name, []))
    end)
    |> Enum.map(fn r ->
      %{
        id: r.id,
        project_id: r.project_id,
        server_id: r.server_id,
        server_name: Map.get(server_names, r.server_id),
        placement_name: r.placement_name,
        observed_version: r.observed_version,
        last_heartbeat_at: r.last_heartbeat_at
      }
    end)
  end

  @impl true
  def converge(%{id: id} = d) do
    Logger.warning(
      "StaleReplicaReaper: pruning orphan replica_state id=#{id} project_id=#{d.project_id} " <>
        "server=#{d.server_name} placement=#{d.placement_name} obs=#{short(d.observed_version)} " <>
        "last_heartbeat=#{d.last_heartbeat_at}"
    )

    case Ash.get(ReplicaState, id, authorize?: false) do
      {:ok, row} ->
        Ash.destroy!(row, authorize?: false)
        :ok

      # Already gone (a heartbeat may have recreated + a concurrent reap removed it):
      # nothing to do.
      {:error, _} ->
        :ok
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def verify(%{id: id}) do
    case Ash.get(ReplicaState, id, authorize?: false) do
      {:error, _} -> :ok
      {:ok, _} -> {:error, :still_present}
    end
  end

  # ---- pure decision core (tested) ----

  @doc """
  True iff the replica is `:down` AND has been stale at least `stale_h` hours — a
  `nil` `last_heartbeat_at` counts as stale (never heard from). A recent heartbeat
  (a VM briefly down mid-swap) is NOT stale, so it's never a prune candidate.
  """
  @spec stale_down?(map(), DateTime.t(), non_neg_integer()) :: boolean()
  def stale_down?(%{health: :down, last_heartbeat_at: nil}, _now, _stale_h), do: true

  def stale_down?(%{health: :down, last_heartbeat_at: %DateTime{} = hb}, now, stale_h),
    do: DateTime.diff(now, hb, :hour) >= stale_h

  def stale_down?(_replica, _now, _stale_h), do: false

  @doc """
  True iff no running VM name on the server carries the row's `observed_version`
  hash — i.e. the row's VM is GONE. A `nil` observed_version (a down row that never
  recorded a version) is treated as orphan. `running_names` must come from a scan
  that covered the server (the caller enforces the covered gate).
  """
  @spec no_backing_vm?(String.t() | nil, [String.t()]) :: boolean()
  def no_backing_vm?(nil, _running_names), do: true

  def no_backing_vm?(observed_version, running_names) when is_binary(observed_version) do
    hash12 = String.slice(observed_version, 0, 12)
    not Enum.any?(running_names, fn n -> is_binary(n) and String.contains?(n, hash12) end)
  end

  # ---- impure shell (kernel truth, mirrors SwapLedger) ----

  # {covered_server_names, %{server_name => [vm_name]}}. A server whose scan errored
  # is excluded from `covered`, so an unreachable host is never misread as "empty".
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
