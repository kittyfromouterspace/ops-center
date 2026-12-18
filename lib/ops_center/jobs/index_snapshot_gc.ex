defmodule OpsCenter.Jobs.IndexSnapshotGc do
  @moduledoc """
  Retention GC for Meilisearch index snapshots (B-094 §6 "N versions
  retained") + stale distribution-temp cleanup. Runs daily via Oban Cron.

  ## Snapshot retention — a count bound AND an age bound

  `IndexArtifact` rows are append-only and content-addressed; the producer
  cuts one per day. We keep the newest #{7} (one week of point-in-time
  baselines, mirroring the PostgreSQL daily-backup depth that B-092 asked
  for); anything older has its `.snapshot` file removed via RPC on every
  **live** server in `present_on_servers`, then the row is destroyed.

  **A count bound alone is not a retention window — it is a floor (B-860).**
  `retention_split/2` deletes nothing whenever there are `@keep_newest` rows or
  fewer, so the moment the producer STOPS, whatever it last cut is pinned
  forever. That is not hypothetical: the B-094 producer went quiet after
  2026-07-04 and its final four snapshots — 134 GB — sat undeletable for 27 days
  on a compute host, ate the headroom the Meili ZFS transport needs to receive, and
  froze half of example_app's search traffic on a 5.3-hour-old corpus. Nothing was
  broken; the GC did exactly what it was written to do, forever.

  So retention is now `newest N` **and** `nothing older than #{14} days`. While a
  producer is alive the age bound never binds (7 daily rows span 6 days, well
  inside 14), so this is a no-op for a healthy system — it activates precisely
  when the producer dies, which is the only case that was broken.

  The age bound applies to the newest row too, deliberately reversing the
  previous "the newest snapshot is never deleted regardless of age" carve-out.
  That rule assumed a live producer, where "newest" means "recent". A baseline
  older than the age bound is not a cold-start baseline, it is garbage: the
  corpus it would restore turns over every ~32 minutes, and the documented
  recovery path for a lost replica is `reset_meili_replica/1` + a full ZFS send,
  not import-snapshot-then-tail. Keeping a month-old baseline costs tens of GB to
  protect a restore nobody would choose.

  ## Orphan `.snapshot` sweep

  Retention above walks ROWS. A `.snapshot` file whose row is gone — or that
  never had one — is invisible to it and survives every pass. `sweep_orphans/0`
  closes that: it lists the artifact directory on each live server and removes
  any `.snapshot` whose hash is not claimed by a current `IndexArtifact` row and
  which is older than the age bound. The age floor is what makes it safe against
  a producer mid-write: a file being created right now cannot be #{14} days old.

  If the row read fails the sweep is SKIPPED entirely — without a known-hash set
  every file looks orphaned, and "the database was briefly unreachable" must
  never read as "delete everything".

  Same safety shape as `ArtifactGc`: if a live peer's file delete fails (node
  down, fs error), the row is kept and retried next tick — a row must never
  outlive its files' accountability, and `:enoent` counts as success.

  **Decommissioned servers are skipped** (`rm_targets/2` intersects
  `present_on_servers` with non-`:offline` `Server` rows). several hosts stayed
  in old rows' `present_on_servers` after the several hosts migration; their
  unreachable RPC deferred those rows forever, so a week's worth of stale 18 GB
  snapshots piled up on the slow `cold` HDD (B-254 — the IndexArtifact analogue of
  the f429e88 ArtifactGc fix). Filtering on operator intent (status) keeps the
  guard intact for reachable `:draining`/`:maintenance` boxes.

  ## Stale `.fusebox-tmp` sweep

  `distribute_artifact` stages transfers as `<name>.fusebox-tmp` and
  atomically renames on verified completion. An interrupted distribution
  (daemon restart mid-stream — observed 2026-06-07 on an old host, a 1 MB
  partial from the 827bccfb re-distribution) leaks the partial forever.
  Any `.fusebox-tmp` under the artifacts tree older than a day is garbage
  by definition: live transfers complete in minutes.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: FuseboxActuator
  alias OpsCenter.Domain.IndexArtifact
  alias OpsCenter.Infrastructure.FirecrackerManager

  require Logger

  @keep_newest 7
  @max_age_days 14
  @rm_rpc_timeout_ms 10_000
  @artifact_dir "/var/lib/firecracker/artifacts/meilisearch"
  @tmp_sweep_cmd "find /var/lib/firecracker/artifacts -name '*.fusebox-tmp' -mmin +1440 -delete -print"
  # `find` applies the AGE half server-side; the ORPHAN half needs the row set,
  # so candidates come back as names and are removed individually.
  @orphan_list_cmd "find #{@artifact_dir} -maxdepth 1 -name '*.snapshot' -mtime +#{@max_age_days} -printf '%f\\n'"

  @impl Oban.Worker
  def perform(_job) do
    gc_snapshots()
    sweep_stale_tmp()
    :ok
  end

  @doc """
  Pure retention split: rows (any order) → `{keep, delete}` by recency.
  The newest `keep_n` stay; ties on timestamp keep both (sort is stable
  on the unique id as tiebreaker via inserted_at usec precision).
  """
  @spec retention_split([struct()], pos_integer()) :: {[struct()], [struct()]}
  def retention_split(rows, keep_n) do
    sorted = Enum.sort_by(rows, & &1.inserted_at, {:desc, DateTime})
    Enum.split(sorted, keep_n)
  end

  @doc """
  Pure retention decision (B-860): a row is garbage if it falls outside the
  newest `keep_n` **or** is older than `max_age_days`, whichever bites first.

  The age term is the one that drains a dead producer. With a live producer
  cutting daily, `keep_n` rows span `keep_n - 1` days and the age bound never
  binds — so for a healthy system this is behaviourally identical to the old
  count-only split, and differs only in the case that was broken.

  Age is measured on `cut_at` (when the snapshot was taken), falling back to
  `inserted_at`, so a row cannot dodge the bound by carrying a nil timestamp.
  """
  @spec expired([struct()], pos_integer(), pos_integer(), DateTime.t()) :: [struct()]
  def expired(rows, keep_n, max_age_days, now) do
    {keep, over_count} = retention_split(rows, keep_n)
    cutoff = DateTime.shift(now, day: -max_age_days)

    over_count ++ Enum.filter(keep, &older_than?(&1, cutoff))
  end

  defp older_than?(row, cutoff) do
    case Map.get(row, :cut_at) || Map.get(row, :inserted_at) do
      %DateTime{} = ts -> DateTime.before?(ts, cutoff)
      _ -> false
    end
  end

  defp gc_snapshots do
    case IndexArtifact.list(authorize?: false) do
      {:ok, rows} ->
        rows
        |> expired(@keep_newest, @max_age_days, DateTime.utc_now())
        |> Enum.each(&gc_one/1)

        # Sweep ONLY with a known row set in hand — see sweep_orphans/1.
        sweep_orphans(MapSet.new(rows, & &1.artifact_hash))

      {:error, reason} ->
        Logger.warning("IndexSnapshotGc: list failed; skipping GC and orphan sweep: #{inspect(reason)}")
    end
  end

  defp gc_one(%IndexArtifact{} = ia) do
    case rm_on_all_servers(ia) do
      :ok ->
        Logger.info(
          "IndexSnapshotGc destroying snapshot #{String.slice(ia.artifact_hash, 0, 12)} " <>
            "(cut_at=#{inspect(ia.cut_at)}, was on #{inspect(ia.present_on_servers)})"
        )

        case IndexArtifact.destroy(ia, authorize?: false) do
          :ok -> :ok
          {:ok, _} -> :ok
          {:error, reason} -> Logger.warning("IndexSnapshotGc destroy failed: #{inspect(reason)}")
        end

      {:error, failures} ->
        Logger.warning("IndexSnapshotGc deferring #{String.slice(ia.artifact_hash, 0, 12)}: #{inspect(failures)}")
    end
  end

  defp rm_on_all_servers(%IndexArtifact{} = ia) do
    case online_server_names() do
      {:error, reason} ->
        # Can't determine which servers are live → don't vacuously destroy a row
        # whose files might still be on disk somewhere. Defer (same guard shape as
        # ArtifactGc's `:no_known_servers`).
        {:error, [{:server_read_failed, reason}]}

      {:ok, online} ->
        # Decommissioned (:offline) servers recorded in present_on_servers —
        # several hosts after the several hosts migration — are gone for good, so
        # their unreachable RPC must not defer GC forever (the IndexArtifact
        # analogue of the f429e88 ArtifactGc stall, B-112 class). Delete only on
        # live servers; a snapshot recorded ONLY on now-dead servers has no live
        # file left to account for, so the row is safe to destroy.
        results =
          ia.present_on_servers
          |> rm_targets(online)
          |> Enum.map(fn server -> {server, rm_one(server, ia.artifact_hash)} end)

        case Enum.reject(results, fn {_, r} -> r == :ok end) do
          [] -> :ok
          failures -> {:error, failures}
        end
    end
  end

  @doc """
  Pure: the servers to actually delete the snapshot file on — the artifact's
  recorded `present_on_servers` intersected with the currently-live (non-offline)
  servers. Decommissioned servers are dropped so their unreachable RPC can't stall
  GC. Public for tests.
  """
  @spec rm_targets([String.t()] | nil, [String.t()]) :: [String.t()]
  def rm_targets(present_on_servers, online_servers) do
    Enum.filter(present_on_servers || [], &(&1 in online_servers))
  end

  # Live servers = all Server rows minus operator-marked :offline (decommissioned).
  # Filters on operator intent (status), not transient reachability, so reachable
  # :draining/:maintenance boxes still get cleaned. Mirrors ArtifactGc.known_servers/0.
  defp online_server_names do
    case Ash.read(OpsCenter.Domain.Server, authorize?: false) do
      {:ok, servers} ->
        {:ok, servers |> Enum.reject(&(&1.status == :offline)) |> Enum.map(& &1.name)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp rm_one(server, hash) do
    path = "/var/lib/firecracker/artifacts/meilisearch/#{hash}.snapshot"

    case FuseboxActuator.resolve_node(%{name: server}) do
      {:ok, node} ->
        if Node.ping(node) == :pong do
          case :rpc.call(node, File, :rm, [path], @rm_rpc_timeout_ms) do
            :ok -> :ok
            {:error, :enoent} -> :ok
            {:error, reason} -> {:error, reason}
            {:badrpc, reason} -> {:error, {:rpc, reason}}
          end
        else
          {:error, :node_unreachable}
        end

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Pure orphan filter (public for testing): of the `.snapshot` FILENAMES `find`
  returned (already age-filtered server-side), the ones whose content hash no
  current `IndexArtifact` row claims.

  A filename is `<sha256>.snapshot`, so the hash is its rootname. Anything that
  does not parse to a claimed hash and is old enough is unreferenced bytes:
  either its row was destroyed without its file (the `rm` failed and the row was
  reaped anyway) or it never had one (the producer wrote and then died).
  """
  @spec orphans([String.t()], MapSet.t()) :: [String.t()]
  def orphans(filenames, known_hashes) do
    Enum.reject(filenames, &MapSet.member?(known_hashes, Path.rootname(&1, ".snapshot")))
  end

  # Removes age-expired `.snapshot` files no IndexArtifact row claims.
  #
  # Retention above walks ROWS, so a file with no row is invisible to it and
  # survives every pass forever — the other half of the B-860 defect. The
  # `-mtime +@max_age_days` floor in @orphan_list_cmd is the safety property:
  # a file a producer is writing right now cannot be two weeks old, so this can
  # never race a live producer no matter what the row set says.
  #
  # `known_hashes` MUST come from a successful read. Callers pass it only on
  # `{:ok, rows}`; an empty set from a genuinely empty table is a legitimate
  # answer (delete every aged file), a failed read is not (delete everything).
  defp sweep_orphans(known_hashes) do
    Enum.each(FirecrackerManager.configured_servers(), fn server ->
      with {:ok, node} <- FuseboxActuator.resolve_node(%{name: server}),
           :pong <- Node.ping(node),
           {out, 0} <-
             :rpc.call(
               node,
               System,
               :cmd,
               ["sh", ["-c", @orphan_list_cmd], [stderr_to_stdout: true]],
               @rm_rpc_timeout_ms
             ) do
        out
        |> String.split("\n", trim: true)
        |> orphans(known_hashes)
        |> Enum.each(&rm_orphan(server, node, &1))
      else
        other ->
          Logger.debug("IndexSnapshotGc: orphan sweep on #{server} skipped: #{inspect(other)}")
      end
    end)
  end

  defp rm_orphan(server, node, filename) do
    path = Path.join(@artifact_dir, filename)

    case :rpc.call(node, File, :rm, [path], @rm_rpc_timeout_ms) do
      :ok ->
        Logger.info("IndexSnapshotGc: removed ORPHAN snapshot #{filename} on #{server} (no IndexArtifact row)")

      {:error, :enoent} ->
        :ok

      other ->
        Logger.warning("IndexSnapshotGc: failed to remove orphan #{filename} on #{server}: #{inspect(other)}")
    end
  end

  defp sweep_stale_tmp do
    Enum.each(FirecrackerManager.configured_servers(), fn server ->
      case FuseboxActuator.resolve_node(%{name: server}) do
        {:ok, node} ->
          case :rpc.call(
                 node,
                 System,
                 :cmd,
                 ["sh", ["-c", @tmp_sweep_cmd], [stderr_to_stdout: true]],
                 @rm_rpc_timeout_ms
               ) do
            {out, 0} ->
              removed = String.split(out, "\n", trim: true)

              if removed != [],
                do: Logger.info("IndexSnapshotGc: removed stale tmp on #{server}: #{inspect(removed)}")

            other ->
              Logger.debug("IndexSnapshotGc: tmp sweep on #{server} skipped: #{inspect(other)}")
          end

        _ ->
          :ok
      end
    end)
  end
end
