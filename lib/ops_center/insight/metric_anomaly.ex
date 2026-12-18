defmodule OpsCenter.Insight.MetricAnomaly do
  @moduledoc """
  B-2483: metric anomaly signals — code finally reads the metrics table for
  anomalies, instead of leaving the numbers to whoever thinks to open
  `query_metrics`.

  Per series — a host `(server, metric_type)` (disk / memory / swap in %, load
  per window) — the scan computes a robust baseline over the last `@baseline_hours`
  of 1-min samples (median + MAD → sigma, so a few extreme minutes do not
  define the baseline) and fires only on a SUSTAINED deviation: the last
  `@sustained_n` consecutive samples all beyond `median + @sigma_factor * sigma`.
  Never per sample. These metrics only meaningfully deviate upward (disk
  filling, memory climbing, load spiking), so only the upper tail counts.

  Volume discipline (the agreed budget, no new noise firehose):

    * a series emits at most once per `@reassert_s` (2 h) while it stays
      sustained — a re-assert keeps the situation alive and marks persistence;
    * a global daily cap `@daily_cap` (config `:ops_center,
      :metric_anomaly_daily_cap`) — a capped scan logs and stops, never spams.

  Emit is best-effort (`Signals.emit/1`), like every other signal writer.

  Replica PSI is deliberately NOT here yet: the psi_* fields are current-only
  on `replica_states` (no history to baseline against). The follow-up path is
  psi columns on `replica_usage_samples` (the 1/min B-670 snapshotter already
  reads `replica_states`); ticketed separately rather than half-built here.

  `deviation?/2` and `baseline_sigma/1` are pure; everything else is reads +
  best-effort writes.
  """

  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Signals
  alias OpsCenter.Repo

  require Ash.Query
  require Logger

  @metric_types [:disk, :memory, :swap, :load]
  @baseline_hours 6
  @sustained_n 3
  @sigma_factor 3.0
  @min_baseline_samples 60
  @reassert_s 2 * 3600
  @default_daily_cap 30

  @typedoc "A series key: server id + name, metric type, and the load window (nil for % metrics)."
  @type key :: {String.t(), String.t(), atom(), String.t() | nil}

  @doc "One scan: read the series, find sustained deviations, emit. Returns the count emitted."
  @spec scan(DateTime.t()) :: non_neg_integer()
  def scan(now \\ DateTime.utc_now()) do
    if capped?(now) do
      Logger.warning("MetricAnomaly: daily cap reached — scan skipped at #{now}")
      0
    else
      now
      |> series()
      |> Enum.flat_map(&deviation/1)
      |> Enum.filter(&fresh_emit?(&1, now))
      |> emit_all(now)
    end
  end

  # --- reads ----------------------------------------------------------------

  @doc """
  Every series worth watching, newest samples last: `%{key => values}`.
  Host metrics: key `{server_id, server_name, metric_type, window}` from the
  `metrics` table. Replica PSI (B-2745): key
  `{server_id, server_name, :psi_<kind>, replica_key}` from
  `replica_usage_samples` — the replica key rides in the window slot so the
  source_ref (and therefore the cooldown) is per replica.
  """
  @spec series(DateTime.t()) :: %{key() => [%{value: float(), at: DateTime.t()}]}
  def series(now) do
    from = DateTime.shift(now, hour: -@baseline_hours)

    host = host_series(now, from)
    psi = psi_series(now, from)

    Map.merge(host, psi)
  end

  defp host_series(_now, from) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT m.server_id::text, s.name AS server_name, m.metric_type, m.value, m.recorded_at,
               m.labels->>'window' AS window
        FROM metrics m JOIN servers s ON s.id = m.server_id
        WHERE m.metric_type = ANY($1) AND m.recorded_at >= $2
        ORDER BY m.recorded_at
        """,
        # The column is text-backed: Postgrex wants binaries, not the atoms.
        [Enum.map(@metric_types, &to_string/1), from],
        timeout: 30_000
      )

    rows
    |> Enum.group_by(fn [id, name, type, _v, _at, window] ->
      {id, name, String.to_existing_atom(type), window}
    end)
    |> Map.new(fn {key, group} ->
      {key, Enum.map(group, fn [_id, _name, _type, v, at, _w] -> %{value: v, at: utc(at)} end)}
    end)
  end

  defp psi_series(_now, from) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT r.server_id::text, s.name AS server_name,
               r.project_id::text, p.slug,
               r.placement_name,
               r.psi_cpu_some_avg10, r.psi_mem_some_avg10, r.psi_io_some_avg10,
               r.sampled_at
        FROM replica_usage_samples r
        JOIN servers s ON s.id = r.server_id
        LEFT JOIN projects p ON p.id = r.project_id
        WHERE r.sampled_at >= $1
          AND (r.psi_cpu_some_avg10 IS NOT NULL
               OR r.psi_mem_some_avg10 IS NOT NULL
               OR r.psi_io_some_avg10 IS NOT NULL)
        ORDER BY r.sampled_at
        """,
        [from],
        timeout: 30_000
      )

    rows
    |> Enum.flat_map(fn [id, name, _pid, slug, placement, cpu, mem, io, at] ->
      replica = placement || "replica"

      [{:psi_cpu, cpu}, {:psi_mem, mem}, {:psi_io, io}]
      |> Enum.reject(fn {_t, v} -> is_nil(v) end)
      |> Enum.map(fn {t, v} ->
        key = {id, name, t, replica}
        %{key: key, value: v * 1.0, at: utc(at), project: slug}
      end)
    end)
    |> Enum.group_by(& &1.key)
    |> Map.new(fn {key, samples} ->
      {key, Enum.map(samples, &%{value: &1.value, at: &1.at, project: &1.project})}
    end)
  end

  # --- the pure core ---------------------------------------------------------

  @doc """
  Is the tail of `values` a sustained deviation (pure)? Returns the deviation
  facts (threshold, median, sigma, value) or nil: the baseline is the samples
  EXCLUDING the tail we test, and the last `opts[:sustained_n]` samples must
  ALL exceed `median + opts[:sigma_factor] * sigma`.
  """
  @spec deviation?([%{value: number()}], keyword()) :: map() | nil
  def deviation?(values, opts \\ []) do
    n = Keyword.get(opts, :sustained_n, @sustained_n)
    factor = Keyword.get(opts, :sigma_factor, @sigma_factor)

    {history, tail} = Enum.split(values, -n)

    if length(tail) >= n and length(history) >= @min_baseline_samples do
      {median, sigma} = baseline_sigma(Enum.map(history, & &1.value))
      threshold = median + factor * sigma

      if Enum.all?(tail, &(&1.value > threshold)) do
        %{
          threshold: threshold,
          median: median,
          sigma: sigma,
          sustained: length(tail),
          value: tail |> List.last() |> Map.get(:value)
        }
      end
    end
  end

  @doc "Robust centre and scale (pure): median and `1.4826 * MAD` (floored at 0.5 so a flat series can't divide the threshold away)."
  @spec baseline_sigma([number()]) :: {float(), float()}
  def baseline_sigma(samples) do
    sorted = Enum.sort(samples)
    median = percentile(sorted, 0.5)

    mad =
      samples
      |> Enum.map(&abs(&1 - median))
      |> Enum.sort()
      |> percentile(0.5)
      |> Kernel.*(1.4826)

    {median, max(mad, 0.5)}
  end

  defp percentile(sorted, q) do
    idx = q * (length(sorted) - 1)
    lo = idx |> floor() |> max(0)
    hi = idx |> ceil() |> min(length(sorted) - 1)
    a = sorted |> Enum.at(lo) |> to_float()
    b = sorted |> Enum.at(hi) |> to_float()
    a + (b - a) * (idx - lo)
  end

  defp to_float(v) when is_integer(v), do: v * 1.0
  defp to_float(v) when is_float(v), do: v

  # --- emit ------------------------------------------------------------------

  defp deviation({key, values}) do
    case deviation?(values) do
      nil -> []
      # B-2745: a PSI series' project rides on its samples (host series have none).
      d -> [%{key: key, facts: d, project: values |> List.last() |> Map.get(:project)}]
    end
  end

  # A series emits at most once per @reassert_s while it stays sustained; the
  # caller only gets here when the deviation IS true right now, so one read of
  # the series' last signal decides.
  defp fresh_emit?(d, now) do
    ref = source_ref(d.key)

    Signal
    |> Ash.Query.filter(kind == :metric_anomaly and source_ref == ^ref)
    |> Ash.Query.sort(observed_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.select([:observed_at])
    |> Ash.read!(authorize?: false)
    |> case do
      [] -> true
      [last] -> DateTime.diff(now, last.observed_at) >= @reassert_s
    end
  rescue
    _ -> true
  end

  defp emit_all(deviations, now) do
    cap = Application.get_env(:ops_center, :metric_anomaly_daily_cap, @default_daily_cap)

    remaining = cap - emitted_today(now)

    Enum.reduce(deviations, 0, fn d, emitted ->
      if emitted >= remaining do
        Logger.warning("MetricAnomaly: daily cap #{cap} reached — dropped #{elem(d.key, 1)} #{elem(d.key, 2)}")

        emitted
      else
        {name, type, window} = {elem(d.key, 1), elem(d.key, 2), elem(d.key, 3)}

        # B-2745: a PSI series is a replica's — name the project too.
        entities =
          Kernel.++(
            ["server:" <> name],
            if(d[:project], do: ["project:" <> d[:project]], else: [])
          )

        Signals.emit(%{
          kind: :metric_anomaly,
          source_ref: source_ref(d.key),
          entities: entities,
          facts: %{
            "metric_type" => to_string(type),
            "window" => window,
            "value" => d.facts.value,
            "median" => round3(d.facts.median),
            "sigma" => round3(d.facts.sigma),
            "threshold" => round3(d.facts.threshold),
            "sustained_samples" => d.facts.sustained
          },
          observed_at: DateTime.truncate(now, :second)
        })

        emitted + 1
      end
    end)
  end

  defp emitted_today(now) do
    midnight = DateTime.truncate(now, :day)

    Signal
    |> Ash.Query.filter(kind == :metric_anomaly and observed_at >= ^midnight)
    |> Ash.count!(authorize?: false)
  rescue
    _ -> 0
  end

  defp capped?(now),
    do: emitted_today(now) >= Application.get_env(:ops_center, :metric_anomaly_daily_cap, @default_daily_cap)

  defp source_ref({id, _name, type, nil}), do: "metric_anomaly:#{id}:#{type}"
  defp source_ref({id, _name, type, window}), do: "metric_anomaly:#{id}:#{type}:#{window}"

  defp round3(v), do: Float.round(v * 1.0, 3)

  defp utc(%DateTime{} = d), do: d
  defp utc(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")
end
