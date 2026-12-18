defmodule OpsCenter.Monitoring.SliWindow do
  @moduledoc """
  ETS-backed rolling windows for SLI burn-rate computation.

  ## Design

  One ETS table per SLI, keyed by `{scope, bucket}`. A bucket is a
  1-minute floor of UTC time. On every telemetry event we increment
  `good_events` or `total_events` for the current bucket.

  The `AlertManager` queries these windows to compute burn rates before
  opening alerts — no raw-table scans, no Oban job for bucket population.

  ## Tables

  | Table | Scope key | What gets counted |
  |---|---|---|
  | `:health_check` | `project_id` | `status == :passing` = good |
  | `:resource_metrics` | `server_id` | disk < 95% = good (for disk alert) |
  | `:reconciler` | `:platform` | any decision row = good (for liveness) |
  | `:database_replication` | `database_name` | lag < 30s = good |
  | `:public_availability` | `domain` | probe 2xx = good |

  ## Flush and rehydration

  `flush/0` persists current ETS counters to the `SloMeasurement` table.
  Called by `Telemetry.Poller` every 10 seconds.

  `rehydrate/1` reads the last N minutes of `SloMeasurement` rows and
  rebuilds ETS tables. Called by `AlertManager` on leader promotion
  (proposal §11.4).
  """

  use GenServer

  alias OpsCenter.Domain.SloMeasurement

  require Logger

  @tables [
    :health_check,
    :resource_metrics,
    :reconciler,
    :database_replication,
    :public_availability
  ]

  @slo_targets %{
    health_check: 0.99,
    resource_metrics: 1.0,
    reconciler: 0.995,
    database_replication: 0.999,
    public_availability: 0.995
  }

  @doc "Return the list of all SLI names."
  @spec slis() :: [atom()]
  def slis, do: @tables

  @doc "Return the SLO target for a given SLI."
  @spec slo_target(atom()) :: float()
  def slo_target(sli), do: Map.get(@slo_targets, sli, 0.995)

  @bucket_seconds 60
  @rehydration_minutes 30

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Record an event in the appropriate SLI window.
  """
  @spec record(atom(), term(), map()) :: :ok
  def record(sli, scope, measurements) do
    bucket = current_bucket()
    key = {scope, bucket}

    case sli do
      :health_check ->
        good? = Map.get(measurements, :good, false)
        increment(:health_check, key, good?, 1)

      :resource_metrics ->
        disk = Map.get(measurements, :disk, 0)
        good? = disk < 95.0
        increment(:resource_metrics, key, good?, 1)

      :reconciler ->
        increment(:reconciler, key, true, 1)

      :database_replication ->
        lag = Map.get(measurements, :lag_seconds, 0)
        good? = lag < 30
        increment(:database_replication, key, good?, 1)

      :public_availability ->
        good? = Map.get(measurements, :good, false)
        increment(:public_availability, key, good?, 1)

      # Cross-repo SLIs (proposal §10, Backlog B-005). All use the same
      # `good` boolean and increment-by-1 shape. SLO targets default to
      # `slo_target/1`'s 0.995 fallback until each SLI is calibrated.
      sli
      when sli in [
             :fusebox_vm_lifecycle,
             :deploy_step,
             :fusebox_host,
             :fusebox_rpc,
             :build_step,
             :host_daemon_request,
             :artifact_copy
           ] ->
        good? = Map.get(measurements, :good, false)
        increment(sli, key, good?, 1)

      _ ->
        :ok
    end
  end

  @doc """
  Query the current burn rate for an SLI over the given window.

  Returns `{:ok, burn_rate}` or `{:error, reason}`.
  Uses the SLI-specific SLO target from `@slo_targets`.
  """
  @spec burn_rate(atom(), term(), pos_integer()) :: {:ok, float()} | {:error, term()}
  def burn_rate(sli, scope, window_minutes) do
    table = table_name(sli)

    if :ets.whereis(table) == :undefined do
      {:error, :table_not_ready}
    else
      now = current_bucket()
      buckets = for i <- 0..(window_minutes - 1), do: now - i * @bucket_seconds

      {good, total} =
        Enum.reduce(buckets, {0, 0}, fn bucket, {g_acc, t_acc} ->
          case :ets.lookup(table, {scope, bucket}) do
            [{_key, g, t}] -> {g_acc + g, t_acc + t}
            [] -> {g_acc, t_acc}
          end
        end)

      if total > 0 do
        attainment = good / total
        slo_target = Map.get(@slo_targets, sli, 0.995)
        burn = (1 - attainment) / (1 - slo_target)
        {:ok, burn}
      else
        {:error, :no_data}
      end
    end
  end

  @doc """
  Compute attainment (good/total) for an SLI/scope over a window.
  Used by the weekly noise report for per-scope attainment.
  """
  @spec attainment(atom(), term(), pos_integer()) :: {:ok, float()} | {:error, term()}
  def attainment(sli, scope, window_minutes) do
    table = table_name(sli)

    if :ets.whereis(table) == :undefined do
      {:error, :table_not_ready}
    else
      now = current_bucket()
      buckets = for i <- 0..(window_minutes - 1), do: now - i * @bucket_seconds

      {good, total} =
        Enum.reduce(buckets, {0, 0}, fn bucket, {g_acc, t_acc} ->
          case :ets.lookup(table, {scope, bucket}) do
            [{_key, g, t}] -> {g_acc + g, t_acc + t}
            [] -> {g_acc, t_acc}
          end
        end)

      if total > 0 do
        {:ok, good / total}
      else
        {:error, :no_data}
      end
    end
  end

  @doc """
  Collect all scopes that have data for a given SLI.
  Returns a list of `{scope, good, total}` tuples.
  """
  @spec all_scopes(atom()) :: [{term(), integer(), integer()}]
  def all_scopes(sli) do
    table = table_name(sli)

    if :ets.whereis(table) == :undefined do
      []
    else
      table
      |> :ets.tab2list()
      |> Enum.group_by(fn {{scope, _bucket}, _good, _total} -> scope end)
      |> Enum.map(fn {scope, entries} ->
        {good, total} =
          Enum.reduce(entries, {0, 0}, fn {_, g, t}, {ga, ta} -> {ga + g, ta + t} end)

        {scope, good, total}
      end)
    end
  end

  @doc """
  Truncate old buckets to prevent unbounded ETS growth.
  """
  @spec prune(atom(), pos_integer()) :: :ok
  def prune(sli, keep_minutes \\ 1440) do
    table = table_name(sli)

    if :ets.whereis(table) != :undefined do
      cutoff = current_bucket() - keep_minutes * @bucket_seconds

      :ets.select_delete(table, [
        {{:_, :"$1"}, [{:<, :"$1", cutoff}], [true]}
      ])
    end

    :ok
  end

  @doc """
  Flush all ETS counters to the `SloMeasurement` table.

  Called by Telemetry.Poller every 10 seconds. Standby nodes also flush
  so their ETS stays warm, but only the leader's ETS drives alerting.
  """
  @spec flush() :: :ok
  def flush do
    Enum.each(@tables, fn sli ->
      table = table_name(sli)

      if :ets.whereis(table) != :undefined do
        sli_key = to_string(sli)

        table
        |> :ets.tab2list()
        |> Enum.each(fn {{scope, bucket}, good, total} ->
          bucket_dt = DateTime.from_unix!(bucket)
          scope_str = if is_atom(scope), do: Atom.to_string(scope), else: to_string(scope)

          SloMeasurement.upsert(
            %{
              sli_key: sli_key,
              scope: scope_str,
              bucket_start: bucket_dt,
              good_events: good,
              total_events: total
            },
            authorize?: false
          )
        end)
      end
    end)

    :ok
  rescue
    e ->
      Logger.warning("SliWindow.flush failed: #{Exception.message(e)}")
      :ok
  catch
    kind, reason ->
      Logger.warning("SliWindow.flush threw #{kind}: #{inspect(reason)}")
      :ok
  end

  @doc """
  Rehydrate ETS tables from the last N minutes of `SloMeasurement` rows.
  """
  @spec rehydrate(pos_integer()) :: :ok
  def rehydrate(minutes \\ @rehydration_minutes) do
    since = DateTime.shift(DateTime.utc_now(), minute: -minutes)

    Enum.each(@tables, fn sli ->
      table = table_name(sli)
      sli_key = to_string(sli)

      if :ets.whereis(table) != :undefined do
        case SloMeasurement.for_sli_and_window(%{sli_key: sli_key, since: since},
               authorize?: false
             ) do
          {:ok, rows} ->
            Enum.each(rows, fn row ->
              scope = parse_scope(row.scope)
              bucket = DateTime.to_unix(row.bucket_start)
              :ets.insert(table, {{scope, bucket}, row.good_events, row.total_events})
            end)

          {:error, reason} ->
            Logger.warning("SliWindow.rehydrate failed for #{sli_key}: #{inspect(reason)}")
        end
      end
    end)

    Logger.info("SliWindow: rehydrated #{@rehydration_minutes} minutes of SLI data from Postgres")
    :ok
  end

  @impl true
  def init(_opts) do
    tables =
      Enum.map(@tables, fn name ->
        table = :ets.new(table_name(name), [:set, :public, read_concurrency: true])
        {name, table}
      end)

    prune_timer = schedule_prune()

    {:ok, %{tables: Map.new(tables), prune_timer: prune_timer}}
  end

  @impl true
  def handle_info(:prune, state) do
    Enum.each(@tables, &prune/1)
    prune_timer = schedule_prune()
    {:noreply, %{state | prune_timer: prune_timer}}
  end

  @impl true
  def terminate(_reason, state) do
    if state[:prune_timer] do
      Process.cancel_timer(state.prune_timer)
    end

    :ok
  end

  defp increment(sli, key, good?, count) do
    table = table_name(sli)

    if :ets.whereis(table) != :undefined do
      :ets.insert_new(table, {key, 0, 0})
      :ets.update_counter(table, key, {3, count})

      if good? do
        :ets.update_counter(table, key, {2, count})
      end
    end

    :ok
  end

  defp current_bucket do
    now = System.system_time(:second)
    div(now, @bucket_seconds) * @bucket_seconds
  end

  defp table_name(sli), do: :"ops_center_sli_#{sli}"

  defp schedule_prune do
    Process.send_after(self(), :prune, to_timeout(minute: 10))
  end

  defp parse_scope("platform"), do: :platform
  defp parse_scope(str), do: str
end
