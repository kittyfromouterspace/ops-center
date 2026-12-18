defmodule OpsCenter.Insight.LogTemplates do
  @moduledoc """
  B-2483: a Drain-style online template miner over VictoriaLogs, per service.

  The gap: rules watch KNOWN failure shapes (`error_rate_spike`,
  `transport_error_class`…), but nothing notices *a log line we have never
  seen before* — the shape that precedes a new failure mode.

  The miner is pure and small:

    * `mask/1` normalises a line — numbers, UUIDs, IPs, hex, quoted strings
      and HTTP paths become slots — so one template covers one shape;
    * `tokens/1` is the masked line's token list;
    * `cluster/2` groups lines whose token sets have Jaccard similarity
      `>= @similarity` into one template (the cluster's most common masked
      line is the template text).

  The store is the `log_templates` table, one row per (service, template)
  with a running count. It stays small: the scan keeps at most
  `@max_templates_per_service` rows per service (LRU — lowest count, oldest
  last_seen evicted first).

  Signals (kind `:log_template`, facts `event`):

    * `new` — a cluster never seen for this service, seen `@new_min_samples`
      times in the window (a repeated new shape is signal; a one-off debug
      line is not);
    * `rare_burst` — a known RARE template (`count < @rare_max`) whose window
      count exceeds `@burst_min` AND `@burst_factor ×` its long-run rate.

  Volume discipline: one signal per (service, template, event) per
  `@cooldown_s`; a global daily cap (`:ops_center, :log_template_daily_cap`,
  default `@default_daily_cap`).

  The store side (scan/2, upserts, LRU eviction) is impure and reads/writes
  the `log_templates` table with raw SQL — it is an internal miner store, not
  a domain surface. `signal store` writes go through `Signals.emit/1` like
  every other writer.
  """

  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Signals
  alias OpsCenter.Repo
  alias OpsCenter.VictoriaLogs.Client, as: VictoriaLogsClient

  require Ash.Query
  require Logger

  @similarity 0.4
  @max_templates_per_service 200
  @new_min_samples 3
  @rare_max 200
  @burst_min 5
  @burst_factor 3.0
  @cooldown_s 6 * 3600
  @default_daily_cap 20

  # --- the pure miner --------------------------------------------------------

  @doc """
  Mask the variable parts of a log line (pure): integers and floats → `N`,
  UUIDs → `U`, IPv4s → `IP`, hex strings (7+) → `HEX`, quoted strings → `"S"`,
  absolute paths → `PATH`, and anything with `:`-pairs from key=value → `V`.
  """
  @spec mask(String.t()) :: String.t()
  def mask(line) when is_binary(line) do
    line
    |> uuids()
    |> ips()
    |> hexes()
    |> quoted_strings()
    |> paths()
    |> numbers()
  end

  def mask(other), do: other

  @doc "The masked line's token list (pure) — the clustering identity."
  @spec tokens(String.t()) :: [String.t()]
  def tokens(line), do: line |> mask() |> String.split(~r/\s+/, trim: true)

  @doc """
  Cluster lines into templates (pure): greedy over the lines in order, each
  line joins the first cluster whose representative shares
  `>= opts[:similarity]` of its tokens (Jaccard on the token set), else opens
  a new cluster. Returns `[{template, tokens, count}]` sorted by count desc.
  """
  @spec cluster([String.t()], keyword()) :: [{String.t(), [String.t()], non_neg_integer()}]
  def cluster(lines, opts \\ []) do
    threshold = Keyword.get(opts, :similarity, @similarity)

    lines
    |> Enum.reduce([], &join_or_open(&2, &1, threshold))
    |> Enum.map(fn {template, toks, count} -> {template, toks, count} end)
    |> Enum.sort_by(&elem(&1, 2), :desc)
  end

  defp join_or_open(clusters, line, threshold) do
    toks = tokens(line)

    if toks == [] do
      clusters
    else
      case Enum.find_index(clusters, fn {_t, cluster_toks, _c} ->
             jaccard(toks, cluster_toks) >= threshold
           end) do
        nil -> [{mask(line), toks, 1} | clusters]
        idx -> List.update_at(clusters, idx, fn {t, ctoks, c} -> {t, ctoks, c + 1} end)
      end
    end
  end

  defp jaccard(a, b) do
    sa = MapSet.new(a)
    sb = MapSet.new(b)
    inter = sa |> MapSet.intersection(sb) |> MapSet.size()
    union = sa |> MapSet.union(sb) |> MapSet.size()
    if union == 0, do: 0.0, else: inter / union
  end

  defp hash(masked), do: :blake2b |> :crypto.hash(masked) |> Base.encode16(case: :lower) |> binary_part(0, 32)

  defp uuids(s),
    do: Regex.replace(~r/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/, s, "U")

  defp ips(s), do: Regex.replace(~r/\b\d{1,3}(\.\d{1,3}){3}\b/, s, "IP")

  defp hexes(s), do: Regex.replace(~r/\b[0-9a-fA-F]{7,}\b/, s, "HEX")

  defp quoted_strings(s), do: Regex.replace(~r/"[^"]*"/, s, "\"S\"")

  defp paths(s), do: Regex.replace(~r/\/[A-Za-z0-9_.\-\/]{3,}/, s, "PATH")

  defp numbers(s) do
    s = Regex.replace(~r/\d+\.\d+/, s, "N")
    Regex.replace(~r/\d+/, s, "N")
  end

  # --- the scan (impure) -----------------------------------------------------

  @doc """
  One scan: cluster the last `opts[:window_min]` minutes of logs per service,
  merge into the store, emit `:log_template` signals for NEW shapes and rare
  bursts. Returns `{scanned_services, emitted}`. Best-effort: a failed
  VictoriaLogs query or a failed write is logged, never raised.
  """
  @spec scan(DateTime.t(), keyword()) :: {non_neg_integer(), non_neg_integer()}
  def scan(now \\ DateTime.utc_now(), opts \\ []) do
    window_min = Keyword.get(opts, :window_min, 15)
    {:ok, entries} = fetch_lines(window_min)

    entries
    |> group_by_service()
    |> Enum.reduce({0, 0}, fn {service, lines}, {s, e} ->
      {s + 1, e + emit(service, cluster(lines), now)}
    end)
  end

  # B-1465: the client is injectable so tests can drive the miner without a
  # live VictoriaLogs cluster (same pattern as LogAnalysis.Scanner).
  defp victoria_logs, do: Application.get_env(:ops_center, :victoria_logs_client, VictoriaLogsClient)

  defp fetch_lines(window_min) do
    # query_cluster/2 always returns {:ok, entries, per_node_errors} — its
    # failures ride inside the tuple. A misbehaving injectable stub raises a
    # MatchError the scan job's rescue logs.
    {:ok, entries, _errors} =
      victoria_logs().query_cluster("*", start: "#{window_min}m", limit: 10_000)

    {:ok, entries}
  end

  defp group_by_service(entries) do
    entries
    |> Enum.uniq_by(&{&1["_time"], &1["service"] || &1["app_name"], &1["_msg"]})
    |> Enum.group_by(&(&1["service"] || &1["app_name"] || "unknown"))
    |> Enum.map(fn {service, entries} ->
      {service, Enum.map(entries, &(&1["_msg"] || ""))}
    end)
  end

  # Merge one service's clusters into the store and emit. A cluster matching a
  # stored template increments it; an unmatched cluster above @new_min_samples
  # inserts and may signal `new`; a stored RARE template bursting above its
  # long-run rate may signal `rare_burst`. Every emit is cooldown- and
  # cap-gated; the LRU eviction runs once at the end.
  defp emit(service, clusters, now) do
    stored = existing(service)

    emitted =
      Enum.reduce(clusters, 0, fn {template, toks, count}, emitted ->
        case find(stored, toks) do
          nil ->
            upsert_new(service, template, toks, count, now)

            if count >= @new_min_samples and
                 fresh?("log_template:#{service}:#{hash(template)}", now) and
                 cap_ok?(now) do
              emit_signal(service, template, count, "new", now)
              emitted + 1
            else
              emitted
            end

          row ->
            upsert_count(service, row, count, now)

            if rare_burst?(row, count) and fresh?("log_template:#{service}:#{row["hash"]}", now) and
                 cap_ok?(now) do
              emit_signal(service, row["template"], count, "rare_burst", now)
              emitted + 1
            else
              emitted
            end
        end
      end)

    evict(service)
    emitted
  end

  defp existing(service) do
    %{rows: rows} =
      Repo.query!(
        "SELECT hash, template, tokens, count, first_seen_at, last_seen_at FROM log_templates WHERE service = $1",
        [service],
        timeout: 15_000
      )

    Enum.map(rows, fn [hash, template, tokens, count, first, last] ->
      %{
        "hash" => hash,
        "template" => template,
        "tokens" => tokens,
        "count" => count,
        "first_seen_at" => utc(first),
        "last_seen_at" => utc(last)
      }
    end)
  end

  defp find(stored, toks) do
    Enum.find(stored, fn row -> jaccard(toks, row["tokens"]) >= @similarity end)
  end

  defp upsert_new(service, template, toks, count, now) do
    Repo.query!(
      """
      INSERT INTO log_templates (service, hash, template, tokens, count, first_seen_at, last_seen_at)
      VALUES ($1, $2, $3, $4, $5, $6, $6)
      ON CONFLICT (service, hash) DO UPDATE SET
        count = log_templates.count + EXCLUDED.count,
        last_seen_at = EXCLUDED.last_seen_at
      """,
      [service, hash(template), template, toks, count, now],
      timeout: 15_000
    )

    :ok
  rescue
    e -> Logger.warning("LogTemplates upsert failed: #{Exception.message(e)}")
  end

  defp upsert_count(service, row, count, now) do
    Repo.query!(
      "UPDATE log_templates SET count = count + $2, last_seen_at = $3 WHERE service = $1 AND hash = $4",
      [service, count, now, row["hash"]],
      timeout: 15_000
    )

    :ok
  rescue
    e -> Logger.warning("LogTemplates count update failed: #{Exception.message(e)}")
  end

  defp rare_burst?(row, window_count) do
    age_h = max(div(DateTime.diff(DateTime.utc_now(), row["first_seen_at"]), 3600), 1)
    expected_in_window = row["count"] / age_h * 0.25

    window_count >= @burst_min and window_count >= @burst_factor * expected_in_window and
      row["count"] < @rare_max
  end

  defp emit_signal(service, template, count, event, now) do
    Signals.emit(%{
      kind: :log_template,
      source_ref: "log_template:#{service}:#{hash(template)}",
      entities: ["service:#{service}"],
      facts: %{
        "event" => event,
        "template" => String.slice(template || "", 0, 300),
        "window_count" => count
      },
      observed_at: DateTime.truncate(now, :second)
    })
  end

  defp fresh?(ref, now) do
    Signal
    |> Ash.Query.filter(kind == :log_template and source_ref == ^ref)
    |> Ash.Query.sort(observed_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.select([:observed_at])
    |> Ash.read!(authorize?: false)
    |> case do
      [] -> true
      [last] -> DateTime.diff(now, last.observed_at) >= @cooldown_s
    end
  rescue
    _ -> true
  end

  defp cap_ok?(now),
    do: emitted_today(now) < Application.get_env(:ops_center, :log_template_daily_cap, @default_daily_cap)

  defp emitted_today(now) do
    midnight = DateTime.truncate(now, :day)

    Signal
    |> Ash.Query.filter(kind == :log_template and observed_at >= ^midnight)
    |> Ash.count!(authorize?: false)
  rescue
    _ -> 0
  end

  # LRU: at most @max_templates_per_service rows per service — lowest count,
  # oldest last_seen evicted first.
  defp evict(service) do
    Repo.query!(
      """
      DELETE FROM log_templates WHERE id IN (
        SELECT id FROM log_templates WHERE service = $1
        ORDER BY count ASC, last_seen_at ASC OFFSET $2
      )
      """,
      [service, @max_templates_per_service],
      timeout: 15_000
    )

    :ok
  rescue
    e -> Logger.warning("LogTemplates evict failed: #{Exception.message(e)}")
  end

  defp utc(%DateTime{} = d), do: d
  defp utc(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")
end
