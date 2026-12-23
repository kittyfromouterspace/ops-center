defmodule OpsCenter.ControlPlane.NetworkPoolPlanner do
  @moduledoc """
  Sizes and provisions `ServerNetworkPool` rows from a project's placement count
  (B-463).

  ## Why this exists

  A pool's usable IP range must cover every VM a `(project, server)` can hold at
  once. During a swap, old + new VMs coexist (2 per placement), and a *co-located*
  project runs N placements on the same host (example_app: web+ingest on a compute host,
  build+parse on a build host). The original backfill carved a fixed `/29` (6 usable)
  for every pair — fine for a single-placement project, but a co-located project
  overruns it: a 2026-07-07 rapid re-deploy pushed two example_app VMs past the
  `/29` and they self-derived onto a colliding fc-bridge address (the B-463 /
  B-079 collision class). Those pools were then widened to `/28` by hand — a DB
  edit a fresh ops_center would not reproduce.

  This module makes the sizing a pure function of the placement count and
  provisions it idempotently, so onboarding a project and a periodic backstop
  both converge every pool to the correct size with no hand-editing.

  ## Sizing

  For a `(project, server)` with `count` co-located placements:

    * **hard floor** (never violate): `2 × count` usable IPs — old + new during a
      swap.
    * **provisioning target** (what we create / widen to): `6 × count` usable IPs
      — the floor plus headroom for the checkout-stacking bursts of a *rapid*
      redeploy (several versions transient at once).

  The target maps to the smallest prefix whose usable count clears it:

    | placements | target usable | prefix | usable |
    |-----------:|--------------:|:------:|-------:|
    |          1 |            14 |  /28   |     14 |
    |          2 |            28 |  /27   |     30 |
    |          3 |            42 |  /26   |     62 |

  A pool is **widened** when its `pool_size` is below the target for its current
  placement count; it is never shrunk (avoids churning a VM's IP for a placement
  removal) and blocks are always carved disjoint from every other pool, every
  reserved static IP, and every address a running VM currently holds (B-798).

  ## Why 14 and not 16 (B-798)

  `@usable_per_placement` was **6** until 2026-07-29, which gave every
  single-placement project a `/29`. Six slots is too few once exclusions are
  subtracted: `reserved_ips/1`, `outgoing_sibling_ips/3` (B-780) and each
  co-located sibling all remove candidates before `derive_ip/4` picks, and
  `{:error, :pool_exhausted}` at zero candidates is reachable rather than
  theoretical.

  The value cannot be chosen freely — blocks are powers of two, so a target must
  clear a `usable_for/1` step or it silently buys the next block up:

    | constant | 1 placement       | 2 placements      | a compute host total |
    |---------:|:------------------|:------------------|--------------:|
    |        6 | /29 → 6u, 8 addr  | /28 → 14u, 16 addr| 6x8 + 16 = 64 |
    |   **14** | **/28 → 14u, 16** | **/27 → 30u, 32** | 6x16 + 32 = 128 |
    |       16 | /27 → 30u, 32     | /26 → 62u, 64     | 6x32 + 64 = 256 |

  At **16** the arithmetic fails outright: `carve_base/7` starts at
  `subnet + span` (the first block is never allocated — it holds the gateway and
  the static platform VMs) and requires `base + span <= subnet + 256`, so six
  `/27`s consume `.32`-`.223` and a 2-placement `/26` has no aligned base left.
  The result is `nil` → `{:error, "no free /26 block"}`, which the hourly
  backstop logs at warning and otherwise swallows.

  **14 doubles every pool and more than doubles collision headroom (1-in-6 →
  1-in-14) while leaving half of each `/24` free.**

  ## What raising it does, measured before the change

  A dry-run against the live fleet on 2026-07-29 planned **13 of 14 pools to
  re-carve** — most current bases are not `/28`-aligned, so few widen in place.
  Every project's VMs therefore move address on their next swap, both because
  `base_ip` moved and because `derive_ip/4` indexes over a candidate list whose
  LENGTH changed. Running VMs keep their address until then, which leaves each
  one briefly outside its own project's new block; that is safe only because
  occupancy now includes live addresses (B-798 step 1) and the incoming VM
  excludes its predecessor's address (B-780).

  The same dry-run WITHOUT live-address occupancy placed four pools directly on
  top of other projects' running VMs (app_c over ops_center on both servers,
  other_app over build_agent on a compute host and over coding_agent on a compute host —
  the last as an *in-place* widen, which reads as the safest outcome in the log).
  That is why step 1 landed first.
  """
  # Provisioning target and hard floor, in usable IPs *per co-located placement*
  # (see the sizing table in @moduledoc).
  import Bitwise

  alias Ecto.Adapters.SQL
  alias OpsCenter.ControlPlane.Composition
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.ServerNetworkPool
  alias OpsCenter.Repo
  alias OpsCenter.Topology

  # --- Pure sizing helpers -------------------------------------------------

  # B-798: raised 6 -> 14 on 2026-07-29. See "Why 14 and not 16" in @moduledoc —
  # this is not a freely tunable number, and 16 makes allocation fail.
  @usable_per_placement 14
  @min_usable_per_placement 2

  # Candidate fc-bridge prefixes, NARROWEST first — `Enum.find` therefore selects
  # the smallest block that clears the target, which is the intent. (The comment
  # here previously said "widest block first", which described neither the list
  # nor the behaviour.) A /26 (62 usable) is the largest we ever hand a single
  # (project, server).
  @prefixes [29, 28, 27, 26]

  @doc "Usable IPs in a prefix (`2^(32-prefix) - 2`, excluding network + broadcast)."
  @spec usable_for(pos_integer()) :: pos_integer()
  def usable_for(prefix) when prefix in 1..31, do: block_span(prefix) - 2

  @doc "Aligned address span of a prefix (`2^(32-prefix)`) — its stride on the /24."
  @spec block_span(pos_integer()) :: pos_integer()
  def block_span(prefix) when prefix in 0..32, do: 1 <<< (32 - prefix)

  @doc "Provisioning target: usable IPs a pool should carry for `count` placements."
  @spec target_usable(non_neg_integer()) :: pos_integer()
  def target_usable(count), do: @usable_per_placement * max(count, 1)

  # --- Reconciliation ------------------------------------------------------
  @doc "Hard floor: the fewest usable IPs a pool may ever have for `count` placements."
  @spec min_usable(non_neg_integer()) :: pos_integer()
  def min_usable(count), do: @min_usable_per_placement * max(count, 1)

  @doc "Smallest prefix whose usable count clears the target for `count` placements."
  @spec target_prefix(non_neg_integer()) :: pos_integer()
  def target_prefix(count) do
    need = target_usable(count)
    Enum.find(@prefixes, List.last(@prefixes), &(usable_for(&1) >= need))
  end

  @doc """
  Co-located placement count for `(placements, server_name)` — how many VMs the
  project runs on that host. At least 1: an un-composed project with no placement
  rows still runs one VM per target server.
  """
  @spec placement_count([Placement.t()] | [map()], String.t()) :: pos_integer()
  def placement_count(placements, server_name) do
    max(1, Enum.count(placements, &(&1.server_name == server_name)))
  end

  @doc """
  Ensure every `(project, target_server)` pair has a correctly-sized pool.

  Idempotent: creates a missing pool, widens one below its target, and leaves a
  correctly-sized pool untouched. Never destroys or shrinks. Carves each new /
  widened block disjoint from all other pools and reserved static IPs, threading
  freshly-created pools through the run so two new pools on the same server can't
  land on the same block.

  Options:
    * `:dry_run` (default `false`) — plan and log, write nothing.

  Returns `{:ok, summary}` where `summary` is a list of
  `{:created | :widened | :unchanged | :skipped | :error, description}` tuples,
  or `{:error, reason}` if the base data could not be read.
  """
  @spec reconcile_all(keyword()) :: {:ok, [tuple()]} | {:error, term()}
  def reconcile_all(opts \\ []) do
    dry_run? = Keyword.get(opts, :dry_run, false)
    with_carve_lock(fn -> do_reconcile_all(dry_run?) end)
  end

  defp do_reconcile_all(dry_run?) do
    # B-798: `read_all(ReplicaState)` is inside the `with` DELIBERATELY, so a
    # failed read aborts the whole reconcile rather than carving blind. Occupancy
    # is a safety input: without it the planner can place a block over an address
    # a running VM still holds and report `:created`/`:widened` cleanly while
    # doing it. Failing open would make "we could not see the VMs" indistinguish-
    # able from "there are no VMs in the way" — the backstop logs the error and
    # the next hourly run retries.
    with {:ok, projects} <- read_all(Project),
         {:ok, servers} <- read_all(Server),
         {:ok, pools} <- read_all(ServerNetworkPool),
         {:ok, placements} <- read_all(Placement),
         {:ok, replicas} <- read_all(ReplicaState) do
      by_project = Enum.group_by(placements, & &1.project_id)
      live_ips = live_ips_by_server(replicas)

      work =
        for project <- Enum.filter(projects, &provisionable?/1),
            placements_for = Map.get(by_project, project.id, []),
            server_name <- servers_for(project, placements_for),
            server = Enum.find(servers, &(&1.name == server_name)),
            server != nil,
            do: {project, server, placements_for}

      {_pools, results} =
        Enum.reduce(work, {pools, []}, fn {project, server, placements_for}, {pools_acc, acc} ->
          {result, pools_acc} =
            ensure_pool(project, server, placements_for, pools_acc, projects, dry_run?, live_ips)

          {pools_acc, [result | acc]}
        end)

      {:ok, Enum.reverse(results)}
    end
  end

  @doc """
  B-37: ensure the pool for exactly one `(project, server)`, with the same reads,
  sizing, carving and occupancy rules as `reconcile_all/1` (all pools, reserved
  static IPs, live VM addresses: B-798). Idempotent.

  For the actuator: a server added to `target_servers` after provisioning has no
  pool until the hourly backstop, but its VM is started at once.

  Returns `{:ok, {action, description}}` or `{:error, reason}`.
  """
  @spec ensure_pool_for(Ecto.UUID.t(), Ecto.UUID.t()) :: {:ok, tuple()} | {:error, term()}
  def ensure_pool_for(project_id, server_id) do
    with_carve_lock(fn -> do_ensure_pool_for(project_id, server_id) end)
  end

  defp do_ensure_pool_for(project_id, server_id) do
    with {:ok, projects} <- read_all(Project),
         {:ok, servers} <- read_all(Server),
         {:ok, pools} <- read_all(ServerNetworkPool),
         {:ok, placements} <- read_all(Placement),
         {:ok, replicas} <- read_all(ReplicaState),
         %{} = project <-
           Enum.find(projects, &(&1.id == project_id)) || {:error, :project_not_found},
         %{} = server <- Enum.find(servers, &(&1.id == server_id)) || {:error, :server_not_found},
         true <- provisionable?(project) || {:error, :not_provisionable} do
      placements_for = Enum.filter(placements, &(&1.project_id == project.id))

      case ensure_pool(
             project,
             server,
             placements_for,
             pools,
             projects,
             false,
             live_ips_by_server(replicas)
           ) do
        {{action, _} = result, _pools} when action in [:created, :widened, :unchanged] ->
          {:ok, result}

        {{_action, desc}, _pools} ->
          {:error, desc}
      end
    end
  end

  # B-37: one transaction-scoped advisory lock serializes every carve (the hourly
  # backstop, an actuator's on-demand ensure, a second dispatch). Without it two
  # carvers read the same free block and both create it: unique_per_replica only
  # covers (project_id, server_id), so blocks of different projects could
  # overlap. The reads happen AFTER the lock, so each carver sees the other's
  # committed pool. Transaction-scoped: released at commit on the same backend
  # (PgBouncer transaction pooling, see Reconciler.Dispatch).
  @carve_lock_key "network_pool_carve"

  @doc false
  def carve_lock_key, do: @carve_lock_key

  defp with_carve_lock(fun) do
    case Repo.transaction(fn ->
           SQL.query!(Repo, "SELECT pg_advisory_xact_lock(hashtext($1::text))", [@carve_lock_key])
           fun.()
         end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  # A project only needs pools if it places VMs. Bare-metal projects (fusebox)
  # run on the host itself and never draw an fc-bridge IP from a pool.
  defp provisionable?(%{deploy_strategy: :bare_metal}), do: false
  defp provisionable?(_), do: true

  # Every server a project runs a VM on: its `target_servers` PLUS every server a
  # placement binds to (a composition can bind a placement to a host not listed in
  # target_servers — example_app's build/parse on a build host). De-duped.
  #
  # The composition's own servers are unioned in too (when materialization is on,
  # i.e. exactly when the reconciler places VMs from the composition). The
  # reconciler cold-starts from live `Composition.expand/1`, but a composition edit
  # does NOT materialize `Placement` rows — so a *newly-added, placement-only*
  # server (e.g. onboarding example_app build/parse onto a build host, 2026-07-20) would
  # be absent from both `target_servers` and the stale `placements`, get no pool,
  # and its cold-started VM would fall back to the stale `Project.vm_ip` (a
  # dead/colliding address). Unioning `Composition.servers/1` closes that: the
  # backstop provisions the pool from the composition alone. Sizing self-corrects
  # (a server not yet in `placements` counts 0 → /29, widened to its true prefix
  # on the next run once `apply_plan` materializes its rows).
  defp servers_for(project, placements) do
    composition_servers =
      if Composition.materialization_enabled?(project),
        do: Composition.servers(project),
        else: []

    Enum.uniq(
      List.wrap(project.target_servers) ++
        Enum.map(placements, & &1.server_name) ++
        composition_servers
    )
  end

  # Create / widen / leave the pool for one (project, server). Returns
  # `{result_tuple, updated_pools}` so the caller threads new blocks forward.
  defp ensure_pool(project, server, placements, pools, projects, dry_run?, live_ips) do
    count = placement_count(placements, server.name)
    prefix = target_prefix(count)
    desired_usable = usable_for(prefix)
    subnet = subnet_int(server.name)
    existing = Enum.find(pools, &(&1.project_id == project.id and &1.server_id == server.id))

    label = "#{project.slug} on #{server.name}"

    cond do
      subnet == nil ->
        {{:skipped, "#{label} (no fc-bridge subnet for server)"}, pools}

      existing == nil ->
        carve_and_create(
          project,
          server,
          subnet,
          prefix,
          desired_usable,
          count,
          pools,
          projects,
          dry_run?,
          label,
          live_ips
        )

      existing.pool_size < desired_usable ->
        carve_and_widen(
          existing,
          server,
          subnet,
          prefix,
          desired_usable,
          count,
          pools,
          projects,
          dry_run?,
          label,
          live_ips
        )

      true ->
        {{:unchanged, "#{label} (#{existing.base_ip}/#{existing.prefix_len}, #{count} placement(s))"}, pools}
    end
  end

  defp carve_and_create(project, server, subnet, prefix, usable, count, pools, projects, dry_run?, label, live_ips) do
    case carve_base(subnet, block_span(prefix), server.id, pools, projects, nil, live_ips) do
      nil ->
        {{:error, "#{label}: no free /#{prefix} block on #{server.name}'s fc-bridge"}, pools}

      base_int ->
        base_ip = int_to_ip(base_int)
        new_pool = pool_map(project.id, server.id, base_ip, prefix, usable)
        desc = "#{label}: /#{prefix} at #{base_ip} (#{count} placement(s), #{usable} usable)"

        if dry_run? do
          {{:created, "[dry-run] #{desc}"}, [new_pool | pools]}
        else
          case ServerNetworkPool.create(pool_map(project.id, server.id, base_ip, prefix, usable),
                 authorize?: false
               ) do
            {:ok, _} -> {{:created, desc}, [new_pool | pools]}
            {:error, reason} -> {{:error, "#{label}: create failed — #{inspect(reason)}"}, pools}
          end
        end
    end
  end

  defp carve_and_widen(existing, server, subnet, prefix, usable, count, pools, projects, dry_run?, label, live_ips) do
    span = block_span(prefix)
    others = List.delete(pools, existing)
    current = ip_to_int(existing.base_ip)

    # Prefer growing in place: if the current base is aligned to the new block and
    # the wider range is free (ignoring the pool being widened), keep it — no VM IP
    # moves for placements that stay put. Otherwise carve a fresh disjoint block.
    base_int =
      if rem(current - subnet, span) == 0 and
           block_free?(current, span, occupied(server.id, others, projects, subnet, live_ips)) do
        current
      else
        carve_base(subnet, span, server.id, others, projects, nil, live_ips)
      end

    case base_int do
      nil ->
        {{:error, "#{label}: no free /#{prefix} block to widen into"}, pools}

      base_int ->
        # --- Block allocation (pure) --------------------------------------------
        base_ip = int_to_ip(base_int)
        widened = pool_map(existing.project_id, server.id, base_ip, prefix, usable)
        updated_pools = [widened | others]

        desc =
          "#{label}: #{existing.base_ip}/#{existing.prefix_len} → #{base_ip}/#{prefix} " <>
            "(#{count} placement(s), #{existing.pool_size} → #{usable} usable)"

        if dry_run? do
          {{:widened, "[dry-run] #{desc}"}, updated_pools}
        else
          case ServerNetworkPool.update(
                 existing,
                 %{base_ip: base_ip, prefix_len: prefix, pool_size: usable},
                 authorize?: false
               ) do
            {:ok, _} -> {{:widened, desc}, updated_pools}
            {:error, reason} -> {{:error, "#{label}: widen failed — #{inspect(reason)}"}, pools}
          end
        end
    end
  end

  @doc """
  First free block of `span` addresses on `server_id`'s fc-bridge `/24`, aligned
  to `span` and disjoint from every existing pool block and reserved static IP.
  Returns the integer base, or `nil` if the `/24` is full. `exclude_pool` (a pool
  struct/map or `nil`) is omitted from the occupancy set — used when widening a
  pool over its own footprint.
  """
  @spec carve_base(
          integer(),
          pos_integer(),
          Ecto.UUID.t(),
          [map()],
          [map()],
          map() | nil,
          %{optional(Ecto.UUID.t()) => MapSet.t(integer())}
        ) :: integer() | nil
  def carve_base(subnet, span, server_id, pools, projects, exclude_pool \\ nil, live_ips \\ %{}) do
    others = if exclude_pool, do: List.delete(pools, exclude_pool), else: pools
    occ = occupied(server_id, others, projects, subnet, live_ips)

    (subnet + span)
    |> Stream.iterate(&(&1 + span))
    |> Stream.take_while(&(&1 + span <= subnet + 256))
    |> Enum.find(&block_free?(&1, span, occ))
  end

  # Every occupied address on this server's /24: the full footprint of each pool
  # block plus the reserved static IPs (gateway .1, build_agent .11, ops_center
  # .12, chat-vm .13, and any project's static vm_ip that lands in this subnet).
  defp occupied(server_id, pools, projects, subnet, live_ips) do
    pool_addrs =
      for pool <- pools,
          pool.server_id == server_id,
          base = ip_to_int(pool.base_ip),
          addr <- base..(base + pool.pool_size + 1),
          into: MapSet.new(),
          do: addr

    pool_addrs
    |> MapSet.union(reserved_ints(subnet, projects))
    |> MapSet.union(Map.get(live_ips, server_id, MapSet.new()))
  end

  @doc """
  B-798: addresses RUNNING VMs currently hold, per server, as integers.

  Occupancy was pool footprints ∪ statics ∪ `Project.vm_ip` — none of which
  says where VMs actually are. A re-carve could therefore place one project's
  new block over an address another project's running VM still held from the
  old layout, and `reconcile_all/1` would report `:created`/`:widened` cleanly
  while doing it. That is latent today and becomes live the moment
  `@usable_per_placement` changes and every pool is re-planned at once.

  `observed_ip` is Fusebox-reported kernel truth (manifest §1.4, single writer
  `HeartbeatPump`), so this is where the VMs are, not where we believe they
  should be. Addresses outside the server's own `/24` are naturally inert: the
  occupancy set is only ever consulted against candidates inside that subnet.
  """
  @spec live_ips_by_server([map()]) :: %{optional(Ecto.UUID.t()) => MapSet.t(integer())}
  def live_ips_by_server(replicas) do
    replicas
    |> Enum.filter(&(is_binary(Map.get(&1, :observed_ip)) and Map.get(&1, :observed_ip) != ""))
    |> Enum.group_by(& &1.server_id, &ip_to_int(&1.observed_ip))
    |> Map.new(fn {server_id, ints} ->
      # --- Small helpers -------------------------------------------------------
      {server_id, ints |> Enum.reject(&is_nil/1) |> MapSet.new()}
    end)
  end

  defp block_free?(base, span, occupied) do
    Enum.all?(base..(base + span - 1), &(not MapSet.member?(occupied, &1)))
  end

  # Static fc-bridge addresses that must never fall inside a pool: the gateway
  # (.1) and the fixed platform VMs (build_agent .11, ops_center .12, chat-vm
  # .13 — B-514) from Topology, plus any project's static `vm_ip` that sits in
  # this /24 (B-079).
  defp reserved_ints(subnet, projects) do
    statics = MapSet.new([subnet + 1, subnet + 11, subnet + 12, subnet + 13])

    vm_ips =
      for %{vm_ip: ip} <- projects,
          is_binary(ip),
          ip != "",
          int = ip_to_int(ip),
          int >>> 8 == subnet >>> 8,
          into: MapSet.new(),
          do: int

    MapSet.union(statics, vm_ips)
  end

  defp subnet_int(server_name) do
    case Topology.fc_bridge_subnet(server_name) do
      nil -> nil
      subnet -> ip_to_int(subnet)
    end
  end

  defp pool_map(project_id, server_id, base_ip, prefix, usable) do
    %{
      project_id: project_id,
      server_id: server_id,
      base_ip: base_ip,
      prefix_len: prefix,
      pool_size: usable
    }
  end

  defp read_all(resource) do
    case Ash.read(resource, authorize?: false) do
      {:ok, records} -> {:ok, records}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ip_to_int(ip) when is_binary(ip) do
    ip
    |> String.split(".")
    |> Enum.reduce(0, fn octet, acc -> (acc <<< 8) + String.to_integer(octet) end)
  end

  defp int_to_ip(int) when is_integer(int) do
    Enum.join([int >>> 24 &&& 0xFF, int >>> 16 &&& 0xFF, int >>> 8 &&& 0xFF, int &&& 0xFF], ".")
  end
end
