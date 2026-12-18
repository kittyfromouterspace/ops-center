defmodule OpsCenter.ControlPlane.HostCapacity do
  @moduledoc """
  B-1187: does a host have room to run two generations of a placement at once?

  `Actuators.Fusebox.swap_deploy_opts/4` decides between a blue-green swap
  (`stop_existing: false` — the old VM stays up beside the new one) and recreate
  semantics (`stop_existing: true`) from exactly one input: whether the placement
  holds a sidecar (`recreate_swap?/1`, B-057/B-872). **Host memory has never been
  consulted.** Nothing asks whether the second generation fits before starting it.

  Today the fleet gets away with it by coincidence: every placement large enough
  to matter — example_app build (48 GiB), compute (32), parse (16), ingest (16) —
  also declares a `sidecar_path`, so the sidecar rule already forces stop-first.
  A large placement WITHOUT one would blue-green and take the host into swap,
  which on a build host cost ~100x indexing throughput rather than a clean OOM
  (B-1183). This module exists so that stops being luck.

  ## Sizing is from CONFIGURED guest memory, never RSS

  This is the whole lesson of B-1183 and it is not negotiable here. Firecracker
  commits guest pages lazily as the guest touches them, so a VM's RSS climbs
  toward its configured size over its lifetime. a build host's memory budget was
  written from RSS shortly after a placement was resized, recorded the two
  example_app VMs at "~24 G" when they were configured for 64 GiB, and the gap only
  bit three weeks later when a redeploy let the build VM grow into all of it.
  A capacity model that reads RSS reproduces that outage exactly.

  ## Why this ships in shadow mode

  Configured memory is the safe number to *reserve* against, but the fleet is
  already overcommitted on paper: a compute host carries ~45 GiB of configured VM memory
  on a 62 GiB host and runs fine, because most VMs never touch their allocation.
  So a strict check would refuse blue-green swaps that work today and trade real
  availability for modelled safety.

  The mode gate resolves that honestly: `:shadow` (default) logs the verdict and
  changes nothing, so the arithmetic can be validated against a fleet whose
  behaviour we already know before it is allowed to act. Graduate by setting

      config :ops_center, :host_capacity_admission_mode, :authoritative

  once the shadow log shows it refusing only swaps that genuinely cannot fit.

  ## Relationship to B-1021 — this module is the consumer, not the model

  B-1021 is the design for host capacity and predates this by two weeks. It
  settled the questions this module only assumes, and anyone extending this
  should read it first:

    * **Reserve, do not observe.** Schedule against declared reservations, never
      observed free memory — observation is racy (two placements in one
      observation window both see the same free memory and both land) and
      burst-blind (on 2026-08-08 a compute host sat at 98.8% swap and 90.4% RAM while
      PSI memory stall read 0.00). This module honours that: every input is a
      declared number.
    * **Capacity is `Server.memory_gb − Σ reservations − headroom`.** The
      arithmetic in `decide/1` is B-1021's, with one shortcut: the reservations
      term is a per-class constant here because `managed_services` carries no
      resource dimension yet. See the note on `@reserve_gb_by_class`.

  So the honest scope of this module is narrow: it is the *admission check* that
  B-1021 §D implies ("surface over-commitment before a scheduler acts on it"),
  wired into the one decision that can act on it today — blue-green vs recreate.
  It is not the capacity model, and it should not grow into one.
  """

  alias OpsCenter.Domain.Placement
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Server

  require Logger

  @typedoc "Everything the arithmetic needs, so the decision is testable without a DB."
  @type inputs :: %{
          capacity_mb: non_neg_integer(),
          committed_mb: non_neg_integer(),
          reserve_mb: non_neg_integer(),
          extra_mb: non_neg_integer()
        }

  @type verdict :: %{
          fits?: boolean(),
          capacity_mb: non_neg_integer(),
          committed_mb: non_neg_integer(),
          reserve_mb: non_neg_integer(),
          extra_mb: non_neg_integer(),
          headroom_mb: integer()
        }

  # PLACEHOLDER. B-1021 already designed the real answer and this is not it.
  #
  # The non-guest consumers are already declared — `managed_services` (B-820,
  # deployed 2026-07-30, 43 rows) carries meilisearch.service, patroni.service,
  # pgbouncer.service, victorialogs.service and the chat-vm pinned_vm, on the
  # right hosts. What it does NOT carry is a resource dimension, which is
  # B-1021's Proposal A (`cpu_units`/`memory_mb`/`disk_gb` on ManagedService,
  # using the still-unused `:data_service` kind). Until that lands, capacity
  # cannot be summed from declarations and this per-class constant stands in.
  #
  # When B-1021 lands, `reserve_mb/1` should become
  # `Σ ManagedService reservations on this host + headroom`, and this constant
  # should be deleted rather than tuned. Two warnings from that ticket that a
  # future tuner needs:
  #
  #   * A reservation is only honest if it equals an ENFORCED ceiling. Meili is
  #     bounded (MemoryHigh/MemoryMax per host) but `control-plane.slice` has
  #     MemoryAccounting with NO MemoryHigh/MemoryMax — Patroni, PgBouncer,
  #     HAProxy and fusebox are measured and unlimited, so any number written
  #     for them today is a guess. Bounding that slice is the prerequisite.
  #   * Do NOT model these as Placements to get one set to sum. `:unplace`
  #     terminates in `stop_vm`, so a row reading "PostgreSQL on server5" is
  #     inside the reconciler's destroy domain (B-1021 §"Why NOT").
  #
  # Per host-class reserve for everything that is NOT a Firecracker guest.
  #
  # build_hosts — 24 GiB, itemised from what B-1183 actually measured on a build host:
  #   Meilisearch anonymous indexing budget  6 GiB (MEILI_MAX_INDEXING_MEMORY)
  #   ZFS ARC cap                            8 GiB
  #   zram real footprint                   ~6 GiB (16 GiB logical at ~2.7x zstd)
  #   OS + fusebox + victorialogs + falco   ~2 GiB
  #   ...plus page cache for the LMDB index, which is not itemised because it is
  #   "whatever is left" — and it is what makes the indexer fast. An earlier
  #   draft of this constant used 16 GiB, which made a 48 GiB blue-green on
  #   a build host come out at EXACTLY zero headroom: the model said "fits" for the
  #   very configuration that had just spent the night swapping. Reserve for the
  #   cache, or the check blesses the outage it exists to prevent.
  #
  # compute — PostgreSQL + PgBouncer + HAProxy + Meilisearch (16-22 GiB
  #   cgroup ceiling) + ARC. Same order of magnitude, different tenants.
  #
  # db_voters — PostgreSQL + ARC, no Firecracker guests at all. 3 GiB, not 8:
  #   the only db_voter is the db voter, and it has 3.73 GiB TOTAL (2 vCPU, 38 GB
  #   disk). An 8 GiB reserve was larger than the entire host — inert today
  #   because nothing schedules guests there, but a constant that exceeds its
  #   host is wrong on its face and would read as a negative capacity the moment
  #   anything asked. It effectively says "no guests here", which is correct.
  #
  # Override per host with `Server.metadata["memory_reserve_gb"]`: a build host's real
  # reserve moved when B-1183 cut its ARC cap from 24 to 8 GiB, and a fleet-wide
  # constant cannot express that.
  @reserve_gb_by_class %{
    "compute" => 24,
    "build_hosts" => 24,
    "db_voters" => 3
  }
  @fallback_reserve_gb 16

  @doc """
  Whether `server` can hold a second generation of this placement.

  Answers `true` when the check cannot be evaluated (unknown host memory, a DB
  read that fails). Failing open is deliberate: this is a guard against a
  hypothetical, and an unavailable capacity read must never be able to convert
  every deploy in the fleet into a stop-first recreate.
  """
  @spec two_generations_fit?(Project.t(), Server.t(), String.t()) :: boolean()
  def two_generations_fit?(project, server, placement_name) do
    case assess(project, server, placement_name) do
      {:ok, verdict} -> verdict.fits?
      :unknown -> true
    end
  end

  @doc """
  The full verdict for `(project, server, placement)`, or `:unknown` when the
  host's memory is not recorded.
  """
  @spec assess(Project.t(), Server.t(), String.t()) :: {:ok, verdict()} | :unknown
  def assess(project, server, placement_name) do
    case capacity_mb(server) do
      capacity_mb when is_integer(capacity_mb) and capacity_mb > 0 ->
        inputs = %{
          capacity_mb: capacity_mb,
          committed_mb: committed_mb(server.name),
          reserve_mb: reserve_mb(server),
          extra_mb: placement_mb(project, server.name, placement_name)
        }

        {:ok, decide(inputs)}

      _ ->
        :unknown
    end
  end

  @doc """
  The pure arithmetic: a second generation fits when the already-committed guest
  memory, plus one more copy of this placement, plus the non-guest reserve, still
  fits in the host.

  `committed_mb` already counts the outgoing generation — the placement is
  assigned to this host — so a blue-green swap costs exactly ONE extra copy, not
  two.
  """
  @spec decide(inputs()) :: verdict()
  def decide(%{capacity_mb: capacity_mb, committed_mb: committed_mb, reserve_mb: reserve_mb, extra_mb: extra_mb}) do
    headroom_mb = capacity_mb - (committed_mb + extra_mb + reserve_mb)

    %{
      fits?: headroom_mb >= 0,
      capacity_mb: capacity_mb,
      committed_mb: committed_mb,
      reserve_mb: reserve_mb,
      extra_mb: extra_mb,
      headroom_mb: headroom_mb
    }
  end

  @doc """
  Configured guest memory already assigned to `server_name`, in MiB.

  Two sources, because placement coverage is partial: only example_app has
  `placements` rows today (B-401's backfill never ran fleet-wide). Every other
  project resolves through `Project.memory_mb` + `target_servers`, so counting
  placements alone would under-count a compute host by ~25 GiB and wave through a swap
  that cannot fit.

  `:bare_metal` projects (Fusebox) are excluded — they are host services, not
  guests, and their memory is part of the reserve rather than of the VM budget.
  """
  @spec committed_mb(String.t()) :: non_neg_integer()
  def committed_mb(server_name) do
    placements = safe_placements()
    projects = safe_projects()

    by_id = Map.new(projects, &{&1.id, &1})
    placed_project_ids = MapSet.new(placements, & &1.project_id)

    from_placements =
      placements
      |> Enum.filter(&(&1.server_name == server_name))
      |> Enum.map(fn pl ->
        pl.memory_mb || Map.get(Map.get(by_id, pl.project_id) || %{}, :memory_mb) || 0
      end)
      |> Enum.sum()

    from_projects =
      projects
      |> Enum.reject(&(&1.id in placed_project_ids))
      |> Enum.reject(&(&1.deploy_strategy == :bare_metal))
      |> Enum.filter(&(server_name in (&1.target_servers || [])))
      |> Enum.map(&(&1.memory_mb || 0))
      |> Enum.sum()

    from_placements + from_projects
  end

  @doc "Configured memory for one placement (placement override → Project fallback), in MiB."
  @spec placement_mb(Project.t(), String.t(), String.t()) :: non_neg_integer()
  def placement_mb(project, server_name, placement_name) do
    res = OpsCenter.ControlPlane.Placements.resources(project, server_name, placement_name)
    res.memory_mb || project.memory_mb || 0
  end

  @doc "Memory reserved for everything that is not a guest, in MiB."
  @spec reserve_mb(Server.t()) :: non_neg_integer()
  def reserve_mb(%{metadata: metadata}) when is_map(metadata) do
    case metadata["memory_reserve_gb"] do
      gb when is_integer(gb) and gb >= 0 ->
        gb * 1024

      _ ->
        metadata["class"]
        |> then(&Map.get(@reserve_gb_by_class, &1, @fallback_reserve_gb))
        |> Kernel.*(1024)
    end
  end

  def reserve_mb(_server), do: @fallback_reserve_gb * 1024

  @doc "Host memory in MiB, or nil when the Server row does not record it."
  @spec capacity_mb(Server.t()) :: non_neg_integer() | nil
  def capacity_mb(%{memory_gb: gb}) when is_integer(gb) and gb > 0, do: gb * 1024
  def capacity_mb(_server), do: nil

  @doc """
  `:shadow` (default) — log the verdict, change nothing.
  `:authoritative` — force stop-first when a second generation will not fit.
  """
  @spec mode() :: :shadow | :authoritative
  def mode do
    case Application.get_env(:ops_center, :host_capacity_admission_mode, :shadow) do
      :authoritative -> :authoritative
      _ -> :shadow
    end
  end

  @doc """
  Whether capacity should force stop-first for this swap, logging either way.

  Returns false in `:shadow` mode no matter what the arithmetic says, so the
  verdict is observable for a soak before it is allowed to change a deploy.
  """
  @spec force_stop_first?(Project.t(), Server.t(), String.t()) :: boolean()
  def force_stop_first?(project, server, placement_name) do
    case assess(project, server, placement_name) do
      {:ok, %{fits?: true}} ->
        false

      {:ok, verdict} ->
        log_refusal(project, server, placement_name, verdict)
        mode() == :authoritative

      :unknown ->
        false
    end
  end

  defp log_refusal(project, server, placement_name, verdict) do
    prefix = if mode() == :authoritative, do: "HostCapacity", else: "HostCapacity[shadow] WOULD"

    Logger.warning(
      "#{prefix} force stop-first: #{project.slug}/#{placement_name} on #{server.name} — " <>
        "committed #{mb(verdict.committed_mb)} + one more copy #{mb(verdict.extra_mb)} + " <>
        "reserve #{mb(verdict.reserve_mb)} exceeds #{mb(verdict.capacity_mb)} " <>
        "by #{mb(abs(verdict.headroom_mb))}"
    )
  end

  defp mb(n), do: "#{Float.round(n / 1024, 1)}GiB"

  defp safe_placements do
    Placement.list!(authorize?: false)
  rescue
    e ->
      Logger.debug("HostCapacity: placement read failed: #{Exception.message(e)}")
      []
  end

  defp safe_projects do
    Project.list!(authorize?: false)
  rescue
    e ->
      Logger.debug("HostCapacity: project read failed: #{Exception.message(e)}")
      []
  end
end
