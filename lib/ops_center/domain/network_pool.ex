defmodule OpsCenter.Domain.NetworkPool do
  @moduledoc """
  Computes hash-derived VM IPs from ServerNetworkPool allocations.

  Each project on each server is allocated a /29 subnet on fc-bridge.
  The VM's IP within the pool is derived deterministically from its
  artifact hash, so phased swaps get unique IPs without coordination.

  Formula (from docs/network-perfect-world.md §IP Address Management):

      base_ip = pool.base_ip  (e.g. "172.20.1.16")
      vm_ip   = base_ip + 1 + rem(erlang.phash2(hash), pool_size)

  Because every artifact hash is unique, every VM instance gets a unique
  IP within the pool. During a swap, old and new VMs coexist on different
  IPs until the old is reaped.

  ## Reserved static IPs (B-079)

  Two projects are placed at *static* fc-bridge IPs rather than through
  this pool allocator: `build_agent` (`172.20.1.11`, an old host-only,
  persistent-sidecar VM the reconciler never swaps) and `ops_center`
  (`.12`, watchdog-managed). The backfill task (`network_pools.backfill`)
  carved the first /29 block starting at `.8`, so those static IPs fall
  *inside* a pool's address range. With no exclusion, `derive_ip` could
  hand a hash-derived IP equal to `build_agent`'s `.11` to another
  project — which is exactly the IP collision that caused the entire
  2026-06-03 build-pipeline outage (two VMs answering ARP for `.11`,
  build_agent's dist/HTTP packets misdelivered to blog → `nodedown`).

  The cure is structural: `resolve_ip/3` collects every *other* project's
  static `vm_ip` and removes those addresses from the candidate set before
  the hash modulo picks one. An exact-string match naturally scopes the
  exclusion to the pool's own subnet (a `.102.x` reservation can never
  match a `.101.x` pool candidate). If every candidate is reserved the
  function returns `{:error, :pool_exhausted}`; callers fall back to the
  project's own static `vm_ip` (its own address is never a collision).
  """

  alias Ash.Error.Query.NotFound
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.ServerNetworkPool

  require Logger

  @spec resolve_ip(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, :no_pool | :pool_exhausted | term()}
  def resolve_ip(project_id, server_id, artifact_hash, placement_name \\ "default") do
    case ServerNetworkPool.for_replica(project_id, server_id, authorize?: false) do
      {:ok, pool} ->
        resolve_placement_ip(pool, project_id, server_id, artifact_hash, placement_name)

      {:error, %NotFound{}} ->
        {:error, :no_pool}

      # B-37: Ash wraps a get's NotFound in an Invalid error class, so the clause
      # above never matched and callers saw an opaque error, not :no_pool.
      {:error, %Ash.Error.Invalid{errors: errors} = err} ->
        if Enum.any?(errors, &match?(%NotFound{}, &1)),
          do: {:error, :no_pool},
          else: {:error, err}

      {:error, _} = err ->
        err
    end
  end

  # B-409: the per-placement dispersion key gives co-located siblings DIFFERENT
  # pool slots, but two labels can still hash to the same slot (`build`+`parse` →
  # .36, 2026-07-06). When >1 placement is co-located on this (project, server) we
  # therefore assign DISTINCT IPs deterministically: resolve "default" first (so
  # its IP stays byte-identical to the pre-co-location derivation), then the rest
  # in name order, each EXCLUDING the IPs already taken by earlier siblings. A
  # single/absent placement, or a name with no placement row, takes the plain
  # derivation unchanged.
  defp resolve_placement_ip(pool, project_id, server_id, artifact_hash, placement_name) do
    reserved =
      project_id
      |> reserved_ips()
      |> MapSet.union(outgoing_sibling_ips(project_id, server_id, artifact_hash))

    names = colocated_names(project_id, server_id)

    if length(names) > 1 and placement_name in names do
      assign_distinct(
        pool,
        artifact_hash,
        order_colocated(names),
        placement_name,
        reserved,
        held_placement_ips(project_id, server_id, artifact_hash)
      )
    else
      derive_ip(
        pool.base_ip,
        pool.pool_size,
        dispersion_key(artifact_hash, placement_name),
        reserved
      )
    end
  end

  # Resolve `ordered_names` in order, each excluding the IPs taken by earlier ones,
  # and return `target`'s IP. Every name ordered before `target` is excluded before
  # `target` derives, so `target` is distinct from all of them (and every later name
  # excludes `target` in turn) — the assignment is distinct + deterministic.
  #
  # B-1437: `held` carries the address each placement's VM ACTUALLY holds, so a
  # sibling that already exists is excluded at its real address instead of at a
  # recomputed guess. See `held_placement_ips/3` for why the guess was unstable.
  defp assign_distinct(pool, artifact_hash, ordered_names, target, reserved, held) do
    ordered_names
    |> Enum.reduce_while({reserved, {:error, :pool_exhausted}}, fn name, {taken, result} ->
      case placement_ip(pool, artifact_hash, name, taken, held) do
        {:ok, ip} when name == target -> {:halt, {taken, {:ok, ip}}}
        {:ok, ip} -> {:cont, {MapSet.put(taken, ip), result}}
        {:error, _} = err when name == target -> {:halt, {taken, err}}
        {:error, _} -> {:cont, {taken, result}}
      end
    end)
    |> elem(1)
  end

  # B-1437: prefer the address this placement is observed to hold over deriving a
  # fresh one — that is what makes the assignment idempotent across the SEPARATE
  # actuator calls that create co-located siblings minutes apart.
  #
  # Two things disqualify the observed address, and both matter:
  #
  #   * An earlier sibling in the order already claimed it. The later one must
  #     move — that tie-break is what lets an existing duplicate self-heal on the
  #     next actuation instead of both siblings being pinned forever by their own
  #     (wrong) observation. a build host 2026-09-08: `build` and `parse` both held
  #     .44, and without this they would both simply keep it.
  #   * It is not in this pool's range. Honouring an out-of-pool address would
  #     make a pool rebase unable to ever migrate its VMs, and would re-pin a
  #     hand-placed VM to the address that put it outside the pool. Such an
  #     address also cannot collide with a pool candidate, so there is nothing
  #     lost by ignoring it.
  defp placement_ip(pool, artifact_hash, name, taken, held) do
    ip = Map.get(held, name)

    if is_binary(ip) and ip != "" and not MapSet.member?(taken, ip) and in_pool?(pool, ip) do
      {:ok, ip}
    else
      derive_ip(pool.base_ip, pool.pool_size, dispersion_key(artifact_hash, name), taken)
    end
  end

  defp in_pool?(pool, ip), do: ip in pool_candidates(pool.base_ip, pool.pool_size)

  # "default" first (its IP must not move), then the remaining names sorted so the
  # exclusion order — and thus every placement's IP — is stable across calls.
  defp order_colocated(names) do
    {defaults, others} = Enum.split_with(names, &(&1 == "default"))
    defaults ++ Enum.sort(others)
  end

  # Placement names co-located on this (project, server). Defensive: any read
  # failure → [] → the plain single-placement derivation (byte-identical).
  defp colocated_names(project_id, server_id) do
    with {:ok, server} <- Ash.get(OpsCenter.Domain.Server, server_id, authorize?: false),
         {:ok, placements} <-
           OpsCenter.Domain.Placement.for_project(project_id, authorize?: false) do
      placements |> Enum.filter(&(&1.server_name == server.name)) |> Enum.map(& &1.name)
    else
      _ -> []
    end
  end

  # B-409: the IP dispersion key. "default" → the bare artifact_hash (byte-identical
  # to the pre-placement derivation); a named placement folds its label in so a
  # co-located sibling on the same hash disperses to a different pool slot.
  defp dispersion_key(artifact_hash, name) when name in [nil, "default"], do: artifact_hash
  defp dispersion_key(artifact_hash, placement_name), do: "#{artifact_hash}:#{placement_name}"

  @doc """
  Pick a deterministic IP from the pool for an artifact hash, skipping
  any address in `reserved`.

  Returns `{:ok, ip}` or `{:error, :pool_exhausted}` when every usable
  address in the pool is reserved. The hash modulo runs over the
  *remaining* candidates so the choice stays stable as long as the
  reserved set is stable.
  """
  @spec derive_ip(String.t(), pos_integer(), String.t(), MapSet.t(String.t())) ::
          {:ok, String.t()} | {:error, :pool_exhausted}
  def derive_ip(base_ip, pool_size, artifact_hash, reserved \\ MapSet.new())

  def derive_ip(base_ip, pool_size, artifact_hash, reserved)
      when is_binary(base_ip) and is_integer(pool_size) and pool_size > 0 do
    case usable_candidates(base_ip, pool_size, reserved) do
      [] ->
        {:error, :pool_exhausted}

      candidates ->
        index = rem(:erlang.phash2(artifact_hash), length(candidates))
        {:ok, Enum.at(candidates, index)}
    end
  end

  @doc """
  The full list of in-pool addresses (`base_ip + 1` .. `base_ip + pool_size`),
  before any reservation is applied. Exposed for the backfill task so it
  can detect a block that overlaps a reserved static IP.
  """
  @spec pool_candidates(String.t(), pos_integer()) :: [String.t()]
  def pool_candidates(base_ip, pool_size) when is_binary(base_ip) and is_integer(pool_size) and pool_size > 0 do
    base = base_ip |> String.split(".") |> Enum.map(&String.to_integer/1)

    for offset <- 1..pool_size, do: add_offset(base, offset)
  end

  defp usable_candidates(base_ip, pool_size, reserved) do
    base_ip
    |> pool_candidates(pool_size)
    |> Enum.reject(&MapSet.member?(reserved, &1))
  end

  defp add_offset([a, b, c, d], offset) do
    new_last = d + offset
    carry = div(new_last, 256)
    "#{a}.#{b}.#{c + carry}.#{rem(new_last, 256)}"
  end

  # Static `vm_ip`s of every OTHER project, as a MapSet of full IP
  # strings. Read defensively: a failed read degrades to "no reservations"
  # (the pre-B-079 behaviour) rather than blocking a deploy on a DB blip —
  # manifest §1.5, a control-plane helper must not crash the swap.
  @doc """
  B-780: addresses this project's OWN still-running VMs hold on this server,
  for versions OTHER than the one being derived.

  The moduledoc promises "during a swap, old and new VMs coexist on different
  IPs until the old is reaped". Nothing enforced it. `reserved_ips/1` excludes
  only OTHER projects' static addresses, so a new artifact could derive straight
  onto the address its own predecessor was still serving from — a 1-in-`pool_size`
  chance per swap, and `pool_size` is 6 for most projects.

  Observed 2026-07-29 on a compute host: `ops-center-23da0140e990` and
  `ops-center-03688e12f3fc` were both configured with 172.20.4.52 (in both
  `recovery.json` files), and the incoming VM won the ARP — so the OLD replica,
  the one blue-green exists to keep serving, became unreachable at its own
  address while still running.

  Scoped to versions that DIFFER from the target so an idempotent restart at the
  same hash still derives its own address unchanged (§3.4.1 requires re-invoking
  a phase to be a no-op). Fails open on any read error: an unavailable
  ReplicaState degrades to today's behaviour rather than blocking a deploy
  (manifest §1.5).
  """
  @spec outgoing_sibling_ips(String.t(), String.t(), String.t()) :: MapSet.t(String.t())
  def outgoing_sibling_ips(project_id, server_id, artifact_hash) do
    require Ash.Query

    ReplicaState
    |> Ash.Query.filter(project_id == ^project_id and server_id == ^server_id)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, replicas} ->
        replicas
        |> Enum.reject(&same_version?(&1.observed_version, artifact_hash))
        |> Enum.map(& &1.observed_ip)
        |> Enum.reject(&(&1 in [nil, ""]))
        |> MapSet.new()

      {:error, reason} ->
        Logger.warning(
          "NetworkPool.outgoing_sibling_ips read failed: #{inspect(reason)} — proceeding without sibling exclusion"
        )

        MapSet.new()
    end
  rescue
    e ->
      Logger.warning(
        "NetworkPool.outgoing_sibling_ips raised: #{Exception.message(e)} — proceeding without sibling exclusion"
      )

      MapSet.new()
  end

  # Tolerant of short/long hash forms so a 12-char prefix never reads as a
  # different version and wrongly excludes a VM's own address.
  defp same_version?(nil, _target), do: false
  defp same_version?(_observed, nil), do: false

  defp same_version?(observed, target) do
    String.starts_with?(observed, target) or String.starts_with?(target, observed)
  end

  @doc """
  B-1437: the address each co-located placement of this (project, server) is
  OBSERVED to hold, for the version being derived — `%{placement_name => ip}`.

  ## Why a lookup and not a derivation

  `assign_distinct/6` guarantees distinct addresses only WITHIN ONE CALL. But
  co-located placements are actuated in SEPARATE calls, minutes apart, so when
  the second one runs it never looked up where its sibling *is* — it re-derived
  where the sibling *would be* and excluded that guess.

  The guess was unstable, because `derive_ip/4` runs its modulo over the
  candidates left after `reserved`, and `reserved` includes
  `outgoing_sibling_ips/3`, which SHRINKS as the previous version's VMs are
  reaped. On a build host 2026-09-08 `build` allocated while the old-version VMs were
  still up and `parse` allocated ~2 min later after they were gone; re-deriving
  "build" under the smaller candidate set named an address build did not hold,
  so parse excluded a phantom and took build's real .44. Both VMs then answered
  ARP for one address and `parse` — 1 of the 6 lakehouse lock nodes — went
  unreachable while still reporting healthy.

  ## Why it is scoped to the SAME version

  This map and `outgoing_sibling_ips/3` partition the replica rows exactly, and
  each half protects a different invariant:

    * same version, SAME placement — this VM restarting at its own address.
      Returned here so re-invoking the phase is a no-op (manifest §3.4.1).
    * same version, OTHER placement — the co-located sibling that already rolled.
      Returned here so it is excluded at its REAL address (this ticket).
    * different version, any placement — the outgoing VM of a swap. Excluded by
      `outgoing_sibling_ips/3` so the incoming VM cannot land on an address its
      own predecessor is still serving from (B-780).

  Widening this to every version would hand a rolling VM its predecessor's
  address and break blue-green, which is why the version scope is load-bearing
  rather than an optimization.

  Deliberately NOT filtered on heartbeat freshness: a time window is what made
  the original derivation unstable, and excluding a stale address costs at most
  one candidate while wrongly re-using a live one costs an outage.

  Fails open to `%{}` on any read error — identical to the pre-B-1437 behaviour
  rather than blocking a deploy on a DB blip (manifest §1.5).
  """
  @spec held_placement_ips(String.t(), String.t(), String.t()) :: %{String.t() => String.t()}
  def held_placement_ips(project_id, server_id, artifact_hash) do
    require Ash.Query

    ReplicaState
    |> Ash.Query.filter(project_id == ^project_id and server_id == ^server_id)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, replicas} ->
        replicas
        |> Enum.filter(&same_version?(&1.observed_version, artifact_hash))
        |> Enum.reject(&(&1.observed_ip in [nil, ""]))
        |> Map.new(&{&1.placement_name || "default", &1.observed_ip})

      {:error, reason} ->
        Logger.warning(
          "NetworkPool.held_placement_ips read failed: #{inspect(reason)} — proceeding without sibling pinning"
        )

        %{}
    end
  rescue
    e ->
      Logger.warning(
        "NetworkPool.held_placement_ips raised: #{Exception.message(e)} — proceeding without sibling pinning"
      )

      %{}
  end

  @spec reserved_ips(String.t()) :: MapSet.t(String.t())
  def reserved_ips(project_id) do
    case Ash.read(Project, authorize?: false) do
      {:ok, projects} ->
        projects
        |> Enum.reject(&(&1.id == project_id))
        |> Enum.map(& &1.vm_ip)
        |> Enum.reject(&(&1 in [nil, ""]))
        |> MapSet.new()

      {:error, reason} ->
        Logger.warning("NetworkPool.reserved_ips read failed: #{inspect(reason)} — proceeding with no reservations")

        MapSet.new()
    end
  rescue
    e ->
      Logger.warning("NetworkPool.reserved_ips raised: #{Exception.message(e)} — proceeding with no reservations")

      MapSet.new()
  end
end
