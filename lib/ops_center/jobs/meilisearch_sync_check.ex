defmodule OpsCenter.Jobs.MeilisearchSyncCheck do
  @moduledoc """
  Periodic check comparing Meilisearch document counts across serving nodes.

  Runs every 15 minutes (Oban cron). Queries each Meilisearch node's `GET /stats`
  once, **sums the serving indexes**, compares the totals + a per-index digest
  across nodes, and submits findings via `AlertManager.submit_findings/1` when a
  node trails the reference beyond the threshold.

  ## The serving set

  Which indexes count as "serving" is deployment config:

      config :ops_center, :meili_serving_index_prefixes, ["docs_", "gold_"]

  The default `[""]` counts every index. Use prefixes to exclude empty legacy
  monoliths or bookkeeping indexes, which would otherwise make every node read
  0 or diverge on data nobody serves. `doc_count` is the sum of the serving
  indexes on every node, so the lag comparison stays like-for-like.

  A legacy index that the application deletes after a committed cutover (B-1918)
  disappears from EVERY node's digest, and `digest_divergence/1` only compares
  buckets that some node reports — so a completed deletion raises nothing,
  while one node still carrying the shard after the others dropped it shows up
  as divergence, which is the truth.

  When sync is healthy, manually resolves any active `meilisearch_sync_lag` alert
  via `Monitoring.resolve_alert_type/1`.

  ## Endpoints — always direct to the container, never HAProxy

  Each node is queried **directly** at its fc-bridge IP on the container port
  (`172.20.N.1:7701`): local node local, peers reachable over wg0 (manifest N2
  / §3.5 — cross-host fc-bridge reachability is transparent). We deliberately do
  NOT use the HAProxy frontend (`:7700`): it load-balances/fails over across
  nodes and would mask exactly the per-node divergence this check exists to
  catch. Each tick also upserts the per-node `IndexReplicaState` (summed shard
  doc count, isIndexing, observed_at, per-shard digest) that `/drift` renders.

  ## Thresholds

  - **Warning** (>5% lag): an old host has 5-10% fewer documents than an old host.
  - **Critical** (>10% lag): an old host has more than 10% fewer documents.

  Both queries require the Meilisearch master key (`MEILISEARCH_MASTER_KEY`,
  delivered to the ops_center VM via a `ContainerBinding`). If the key is not
  configured, the check is skipped.
  """

  use Oban.Worker, queue: :default, max_attempts: 2

  alias OpsCenter.ControlPlane.MeiliReplication
  alias OpsCenter.Domain.IndexReplicaState
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.AlertManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.MeilisearchSyncLag

  require Logger

  @container_port 7701
  @lag_warning_threshold 0.05
  @lag_critical_threshold 0.10
  @abs_min_docs 1_000

  # Robust active/active convergence: a per-node digest keyed by shard uid. The
  # `/stats` read already returns every shard's doc count, so the digest is free
  # (no extra query) and pins down *which* shard two nodes diverge on and by how
  # much (e.g. one node missing millions of docs in one index) — the
  # signal the blind monolith read never had. `digest_divergence/1` derives the
  # facet set from the digest itself, so this shape is not hardcoded here.
  # Per-shard-bucket relative divergence that flags the index as non-convergent.
  @convergence_divergence_threshold 0.02

  @impl Oban.Worker
  def perform(_job) do
    master_key = Application.get_env(:ops_center, :meilisearch_master_key)

    if is_nil(master_key) or master_key == "" do
      Logger.debug("MeilisearchSyncCheck: MEILISEARCH_MASTER_KEY not configured, skipping")
      {:ok, :skipped}
    else
      check_sync(master_key)
      :ok
    end
  end

  defp check_sync(master_key) do
    headers = [{"authorization", "Bearer #{master_key}"}]

    # Fleet-aware (B-195 — was several hosts-hardcoded, broken on the several hosts fleet):
    # the meili nodes + their roles come from `MeiliReplication.topology/0`
    # (primary + replicas when replication is on, else `:standalone` per-node).
    # Query each container DIRECTLY at <fc-bridge-ip>:7701 — never the HAProxy
    # frontend (it load-balances/fails over and would hide per-node lag).
    topology = MeiliReplication.topology()

    observed =
      Enum.map(topology, fn %{server: server, role: role, replica: replica} ->
        case fetch_stats(server, headers) do
          {:ok, stats} ->
            hwm =
              if replica,
                do: MeiliReplication.replica_state(replica),
                else: %{received_hwm: nil, adopted_hwm: nil}

            digest = build_digest(stats)
            record_replica_state(server, stats, role, hwm, digest)
            {server, role, stats.doc_count, digest}

          {:error, reason} ->
            Logger.warning("MeilisearchSyncCheck: #{server} fetch failed — #{inspect(reason)}")
            {server, role, :error, nil}
        end
      end)

    # Reap rows for servers that have left the meili topology (e.g. a
    # decommissioned host). The upsert above only ever touches in-topology
    # servers, so without this an old node's last row lingers on /drift forever
    # — several hosts sat frozen at their 2026-06-13 cutover doc counts (B-168) and
    # also skewed the divergence %. This job is the single writer (R9), so the
    # prune belongs here.
    prune_departed_replica_states(Enum.map(topology, & &1.server))

    # The `:build` row (B-454 — the transport topology's builder) is recorded for
    # /drift + the MeiliServingStale rule but EXCLUDED from both evals: it is
    # expected to run ahead of serving between ships, so comparing it against the
    # serving pair would alert on the by-design transport lag, not on divergence.
    evaluate_lag(for {s, r, d, _dig} <- observed, r != :build, do: {s, r, d})

    evaluate_convergence(for {s, r, d, dig} <- observed, r != :build, is_integer(d) and is_map(dig), do: {s, dig})
  end

  @doc false
  # Destroy any IndexReplicaState row whose server is no longer in the topology.
  # Public for testing; called only from `check_sync/1`.
  def prune_departed_replica_states(current_servers) do
    case IndexReplicaState.list(authorize?: false) do
      {:ok, rows} ->
        rows
        |> Enum.reject(&(&1.server_name in current_servers))
        |> Enum.each(fn stale ->
          case Ash.destroy(stale, authorize?: false) do
            :ok ->
              Logger.info("MeilisearchSyncCheck: pruned IndexReplicaState for departed #{stale.server_name}")

            {:ok, _} ->
              Logger.info("MeilisearchSyncCheck: pruned IndexReplicaState for departed #{stale.server_name}")

            {:error, reason} ->
              Logger.warning("MeilisearchSyncCheck: prune failed for #{stale.server_name}: #{inspect(reason)}")
          end
        end)

      {:error, reason} ->
        Logger.warning("MeilisearchSyncCheck: could not list replica states for prune: #{inspect(reason)}")
    end
  end

  # B-094 §4 / B-195: persist per-node observed index state (+ role + replica HWMs)
  # so /drift can show it. This job is the single writer of IndexReplicaState (R9).
  defp record_replica_state(server, %{doc_count: count, is_indexing: indexing?}, role, hwm, digest) do
    case IndexReplicaState.upsert(
           %{
             server_name: server,
             doc_count: count,
             is_indexing: indexing?,
             observed_at: DateTime.utc_now(),
             meili_role: role,
             received_hwm: hwm[:received_hwm],
             adopted_hwm: hwm[:adopted_hwm],
             facet_digest: digest
           },
           authorize?: false
         ) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("MeilisearchSyncCheck: replica-state upsert failed: #{inspect(reason)}")
    end
  end

  # The convergence digest, built for free from the same `/stats` read: total
  # docs + a per-shard-uid count map. `digest_divergence/1` treats "shard" as a
  # facet whose buckets are shard uids, so a node missing (or short on) a shard
  # surfaces as that shard's spread across nodes.
  defp build_digest(%{doc_count: total, shard_counts: shards}), do: %{"total" => total, "shard" => shards}

  # Cross-node convergence: for every facet bucket, the relative spread across
  # nodes ((max-min)/max). The worst bucket is the divergence signal — the thing
  # the old active/active build never measured. Emits telemetry + a structured log
  # every tick (visibility first, manifest §1.6); the alert + per-partition
  # auto-heal build on top of this. No-op for <2 readable nodes.
  defp evaluate_convergence(node_digests) when length(node_digests) < 2, do: :ok

  defp evaluate_convergence(node_digests) do
    result = digest_divergence(node_digests)

    :telemetry.execute(
      [:ops_center, :meili, :convergence],
      %{divergence: result.worst_divergence},
      %{facet: result.worst_facet, bucket: result.worst_bucket}
    )

    if result.worst_divergence >= @convergence_divergence_threshold do
      Logger.warning(
        "MeilisearchSyncCheck: index DIVERGENCE #{Float.round(result.worst_divergence * 100, 1)}% " <>
          "on #{result.worst_facet}=#{result.worst_bucket} #{inspect(result.worst_counts)} — nodes are serving different data"
      )
    else
      Logger.debug("MeilisearchSyncCheck: convergence ok (worst #{Float.round(result.worst_divergence * 100, 2)}%)")
    end

    :ok
  end

  @doc """
  Pure cross-node divergence over faceted digests. `node_digests` is a list of
  `{server, %{"total" => n, "<facet>" => %{"<bucket>" => count}}}`. Returns the
  worst bucket's relative spread `(max-min)/max` across nodes, with the facet,
  bucket and per-node counts. Unit-tested.
  """
  @spec digest_divergence([{String.t(), map()}]) :: %{
          worst_divergence: float(),
          worst_facet: String.t() | nil,
          worst_bucket: String.t() | nil,
          worst_counts: map()
        }
  def digest_divergence(node_digests) do
    # Derive the facet set from the digests themselves (map-valued keys are
    # facets; the scalar "total" is always compared). Data-driven so the digest
    # shape — per-shard today, faceted before — isn't hardcoded here.
    facet_names =
      node_digests
      |> Enum.flat_map(fn {_s, d} ->
        if is_map(d), do: for({k, v} <- d, is_map(v), do: k), else: []
      end)
      |> Enum.uniq()

    facets = ["total" | facet_names]

    buckets =
      for facet <- facets,
          bucket <- facet_buckets(node_digests, facet),
          uniq: true,
          do: {facet, bucket}

    buckets
    |> Enum.map(fn {facet, bucket} ->
      counts =
        for {server, digest} <- node_digests,
            into: %{},
            do: {server, bucket_count(digest, facet, bucket)}

      vals = Map.values(counts)
      max = Enum.max(vals, fn -> 0 end)
      min = Enum.min(vals, fn -> 0 end)
      div = if max > 0, do: (max - min) / max, else: 0.0
      %{worst_divergence: div, worst_facet: facet, worst_bucket: bucket, worst_counts: counts}
    end)
    |> Enum.max_by(& &1.worst_divergence, fn ->
      %{worst_divergence: 0.0, worst_facet: nil, worst_bucket: nil, worst_counts: %{}}
    end)
  end

  defp facet_buckets(_node_digests, "total"), do: ["total"]

  defp facet_buckets(node_digests, facet) do
    for {_s, digest} <- node_digests,
        is_map(digest),
        bucket <- Map.keys(Map.get(digest, facet) || %{}),
        uniq: true,
        do: bucket
  end

  defp bucket_count(digest, "total", _bucket), do: (is_map(digest) && digest["total"]) || 0
  defp bucket_count(digest, facet, bucket), do: get_in(digest, [facet, bucket]) || 0

  # One `GET /stats` per node returns every index's counts at once. We keep only
  # the serving indexes, sum their `numberOfDocuments`, OR their `isIndexing`,
  # and return the per-index map for the digest.
  defp fetch_stats(server, headers) do
    ip = FirecrackerManager.fc_bridge_ip(server)
    url = "http://#{ip}:#{@container_port}/stats"

    case Req.get(url,
           headers: headers,
           receive_timeout: 10_000,
           connect_options: [timeout: 5_000]
         ) do
      {:ok, %{status: 200, body: %{"indexes" => indexes}}} when is_map(indexes) ->
        {:ok, serving_stats(indexes)}

      {:ok, %{status: status, body: body}} ->
        Logger.warning(
          "MeilisearchSyncCheck: unexpected #{status} from #{url}: #{body |> inspect() |> String.slice(0, 200)}"
        )

        {:error, "HTTP #{status}"}

      {:error, reason} ->
        Logger.warning("MeilisearchSyncCheck: request failed to #{url}: #{inspect(reason)}")

        {:error, reason}
    end
  end

  @doc """
  Pure: the serving-set summary of a `GET /stats` `indexes` map — every
  serving index (see `:meili_serving_index_prefixes`), their summed
  `numberOfDocuments`, whether any is indexing, and the per-index count map
  the digest is built from. Unit-tested.
  """
  @spec serving_stats(map()) :: %{
          doc_count: non_neg_integer(),
          is_indexing: boolean(),
          shard_counts: map()
        }
  def serving_stats(indexes) when is_map(indexes) do
    serving = for {uid, s} <- indexes, serving_index?(uid), is_map(s), do: {uid, s}

    shard_counts = Map.new(serving, fn {uid, s} -> {uid, s["numberOfDocuments"] || 0} end)

    %{
      doc_count: shard_counts |> Map.values() |> Enum.sum(),
      is_indexing: Enum.any?(serving, fn {_uid, s} -> s["isIndexing"] == true end),
      shard_counts: shard_counts
    }
  end

  defp serving_index?(uid) when is_binary(uid), do: Enum.any?(serving_prefixes(), &String.starts_with?(uid, &1))

  defp serving_index?(_uid), do: false

  defp serving_prefixes, do: Application.get_env(:ops_center, :meili_serving_index_prefixes, [""])

  # B-195: fleet-aware lag eval. The reference is the PRIMARY (the index writer;
  # in standalone mode, the first readable node). Every other node should match it
  # once built/replicated — alert the worst laggard, resolve when all are in
  # tolerance. Reuses the pure `lag_decision/2` (reference vs node).
  defp evaluate_lag(observed) do
    readable = for {server, role, docs} <- observed, is_integer(docs), do: {server, role, docs}

    case reference(readable) do
      nil ->
        :ok

      {ref_server, ref_docs} ->
        laggards =
          for {server, _role, docs} <- readable,
              server != ref_server,
              {:alert, severity, lag_pct} <- [lag_decision(ref_docs, docs)],
              do: {server, docs, severity, lag_pct}

        case Enum.max_by(laggards, fn {_, _, _, pct} -> pct end, fn -> nil end) do
          nil ->
            Monitoring.resolve_alert_type(:meilisearch_sync_lag)

          {server, docs, severity, lag_pct} ->
            finding = %Finding{
              rule_module: MeilisearchSyncLag,
              scope_key: "meilisearch",
              severity: severity,
              message: "Meilisearch sync lag: #{server}=#{docs} docs vs #{ref_server}=#{ref_docs} (#{lag_pct}% behind)",
              metadata: %{
                "reference_server" => ref_server,
                "reference_docs" => ref_docs,
                "lagging_server" => server,
                "lagging_docs" => docs,
                "lag_pct" => lag_pct,
                "doc_diff" => ref_docs - docs
              }
            }

            Logger.warning("MeilisearchSyncCheck: #{finding.message}")
            AlertManager.submit_findings([finding])
        end
    end
  end

  # Reference node the others are compared against: the primary if readable, else
  # the highest-doc-count node (the most-built one — others lagging it is the signal).
  defp reference(readable) do
    primary = Enum.find(readable, fn {_, role, _} -> role == :primary end)
    fallback = Enum.max_by(readable, fn {_, _, docs} -> docs end, fn -> nil end)

    case primary || fallback do
      {server, _role, docs} -> {server, docs}
      nil -> nil
    end
  end

  @doc """
  Pure sync-lag decision, split out so it is unit-testable without HTTP.

  Given an old host and an old host document counts (each node tail-builds its own
  index since B-094 Phase 2), returns:

    * `{:alert, :warning | :critical, lag_pct}` — an old host trails an old host by
      ≥5% / ≥10%.
    * `:healthy` — within tolerance (or an old host is ahead); the caller resolves
      any active alert.
    * `{:skip, reason}` — too few docs to judge, or an old host reports 0 (a
      degenerate/fresh-index state that must not raise a 100%-lag alert).
  """
  @spec lag_decision(non_neg_integer(), non_neg_integer()) ::
          {:alert, :warning | :critical, float()} | :healthy | {:skip, String.t()}
  def lag_decision(s1_count, s2_count) when s1_count < @abs_min_docs and s2_count < @abs_min_docs do
    {:skip, "both servers below #{@abs_min_docs} docs"}
  end

  def lag_decision(0, _s2_count), do: {:skip, "the reference server reports 0 docs"}

  def lag_decision(s1_count, s2_count) when s1_count > 0 do
    # Clamp with 0.0 (not 0) so the ratio stays a float when an old host is ahead —
    # otherwise `max(-0.05, 0)` yields the integer 0 and Float.round/2 raises.
    lag_ratio = max((s1_count - s2_count) / s1_count, 0.0)
    lag_pct = Float.round(lag_ratio * 100, 1)

    cond do
      lag_ratio >= @lag_critical_threshold -> {:alert, :critical, lag_pct}
      lag_ratio >= @lag_warning_threshold -> {:alert, :warning, lag_pct}
      true -> :healthy
    end
  end
end
