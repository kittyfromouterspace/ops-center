defmodule OpsCenter.Monitoring.Rules.MeilisearchTaskBacklog do
  @moduledoc """
  Meilisearch has a sustained indexing task backlog on a host.

  This is the alert B-113 owed after the 2026-06-07 WIPO ingest incident:
  tiny documentAdditionOrUpdate tasks accumulated faster than LMDB could fsync,
  saturating md2 on both hosts. ExampleApp now backpressures at 200 enqueued tasks,
  so this rule warns at the same boundary and goes critical when the queue is
  clearly running away.

  ## Only the indexing host is measurable (B-833)

  This used to evaluate every host in `FirecrackerManager.configured_servers/0`.
  On a *serving* host the number it read was not that host's work.

  Serving nodes do not own their Meilisearch index. Activation replaces the whole
  dataset — `zfs destroy -r rpool/meili` then `zfs clone rpool/meili_recvbase@…`
  — and **Meilisearch keeps its task database inside its data directory**, so the
  clone carries the builder's task queue verbatim: enqueued, processing and
  succeeded alike. Measured 2026-07-30, the same minute on two hosts: a compute host
  (serving) latest task uid 503,703 / 498,114 succeeded; a build host (builder) uid
  503,844 / 498,219. Contiguous uids across two machines, and half a million
  "succeeded" tasks on a node that indexes nothing — inherited, not performed.

  So on a serving host the reading was:

    * **non-actionable** — nothing done there changes it; the next adoption
      overwrites it wholesale;
    * **triple-counted** — one builder backlog fired on a compute host, a compute host AND the
      builder;
    * **stale by construction** — it reflects the builder's queue as of the last
      adoption, ~40 minutes earlier;
    * **bursty** — observed falling 191 → 0 within minutes as a fresh clone landed.

  The queue is now read only on `MeiliReplication.build_server/0`, the single
  host that indexes. That is the same config the replication controller steers
  by (§4: one writer for the fact "who builds"), so when the build role moved
  a build host → a build host this rule followed it without a second edit. It also keeps
  the rule off a build host, whose Meilisearch is lakehouse-testing rather than
  production and is being phased out.

  What was actually wanted on the serving side — "is this host's index stale?" —
  is `MeiliReplicationLag`, which alerts on the replication lag the activation
  controller already measures.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.ControlPlane.MeiliReplication
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :gap,
      action: nil,
      note: "Pausing example_app :ingestion would need a project-scoped queue-pause action."
    }

  @container_port 7701
  @warning_threshold 200
  @critical_threshold 1_000

  @impl true
  def runbook_path, do: "meilisearch.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2026-06-15 00:00:00Z]

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "Meilisearch indexing tasks are backing up. Pause example_app :ingestion if " <>
      "the count keeps rising, verify LocalIndexReconciler backpressure, and " <>
      "watch host disk util/Patroni latency. Runbook: meilisearch.md."
  end

  @impl true
  def evaluate do
    master_key = Application.get_env(:ops_center, :meilisearch_master_key)

    if is_nil(master_key) or master_key == "" do
      []
    else
      headers = [{"authorization", "Bearer #{master_key}"}]

      indexing_servers()
      |> Enum.map(fn server -> {server, enqueued_count(server, headers)} end)
      |> Enum.flat_map(fn {server, count} -> finding(server, count) end)
    end
  rescue
    e ->
      Logger.warning("MeilisearchTaskBacklog.evaluate failed: #{Exception.message(e)}")
      []
  end

  @doc """
  The hosts whose enqueued-task count is their OWN work (B-833).

  `MeiliReplication.build_server/0` is the single indexer. Serving targets are
  excluded explicitly rather than by trusting the two settings to stay disjoint:
  if a misconfiguration ever named the same host as both builder and serving
  target, its queue would again be partly inherited, and the safe reading of an
  ambiguous host is "do not alert" — a missed backlog is recoverable, a
  permanently-wrong alert on a host nobody can act on is the thing this ticket
  removed.

  Returns `[]` when no builder is configured, so a fleet with replication
  unconfigured is silent rather than guessing.
  """
  @spec indexing_servers() :: [String.t()]
  def indexing_servers do
    serving =
      MeiliReplication.serving_targets()
      |> Enum.map(fn t -> t[:server] || t["server"] end)
      |> Enum.reject(&is_nil/1)

    case MeiliReplication.build_server() do
      builder when is_binary(builder) -> [builder] -- serving
      _ -> []
    end
  end

  @doc false
  @spec finding(String.t(), {:ok, non_neg_integer()} | :unknown) :: [Finding.t()]
  def finding(_server, :unknown), do: []

  def finding(server, {:ok, count}) when count > @warning_threshold do
    severity = if count > @critical_threshold, do: :critical, else: :warning

    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: server,
        severity: severity,
        message:
          "Meilisearch has #{count} enqueued indexing task(s) on #{server} " <>
            "(warning > #{@warning_threshold}, critical > #{@critical_threshold})",
        metadata: %{
          "server" => server,
          "enqueued_tasks" => count,
          "warning_threshold" => @warning_threshold,
          "critical_threshold" => @critical_threshold
        }
      }
    ]
  end

  def finding(_server, {:ok, _count}), do: []

  defp enqueued_count(server, headers) do
    ip = FirecrackerManager.fc_bridge_ip(server)
    url = "http://#{ip}:#{@container_port}/tasks?statuses=enqueued&limit=1"

    case Req.get(url,
           headers: headers,
           receive_timeout: 10_000,
           connect_options: [timeout: 5_000]
         ) do
      {:ok, %{status: 200, body: %{"total" => total}}} when is_integer(total) ->
        {:ok, total}

      {:ok, %{status: status, body: body}} ->
        Logger.warning("MeilisearchTaskBacklog: unexpected #{status} from #{url}: #{inspect(body)}")

        :unknown

      {:error, reason} ->
        Logger.warning("MeilisearchTaskBacklog: request failed to #{url}: #{inspect(reason)}")
        :unknown
    end
  end
end
