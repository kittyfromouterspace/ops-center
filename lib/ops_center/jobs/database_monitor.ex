defmodule OpsCenter.Jobs.DatabaseMonitor do
  @moduledoc """
  Discovers databases from PostgreSQL catalog and persists them as Database records.
  Also collects connection counts from pg_stat_database.

  B-156: after the upsert sweep, **prunes** any `Database` row whose name is no
  longer in the catalog scan. Without this the registry only ever grew —
  `upsert_from_pg` never deletes — so a dropped database lingered on `/drift`
  with its last-known size forever (cafemanager 425 MB, ops_center_recover 112
  MB, project_a, old_app_prod all had to be hand-deleted on 2026-06-11).
  Observed reality is authoritative (manifest §1.4): the catalog is the source
  of truth, the registry mirrors it.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Domain.Database
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.MariaDBAdmin
  alias OpsCenter.Infrastructure.Patroni
  alias OpsCenter.Infrastructure.PostgresMonitor
  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenter.Topology

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    case PostgresMonitor.list_databases() do
      {:ok, databases} ->
        results =
          for db <- databases do
            persist_database(db, now)
          end

        persisted = Enum.count(results, &match?({:ok, _}, &1))

        # B-156: drop registry rows for databases that vanished from the catalog.
        # Guard on a non-empty scan so a transient empty read can't wipe the
        # registry (the catalog always returns at least `postgres` + ops_center).
        if databases != [] do
          prune_vanished(MapSet.new(databases, & &1["name"]))
        end

        # B-2612: every project database lives on the one Patroni cluster, so
        # each one's primary is the confirmed leader.
        record_primary(safe_cluster())

        # B-4732: MariaDB sweep (separate engine, separate hosts — no-ops
        # entirely when no MariaDB hosts are configured).
        mariadb_sweep()

        Broadcaster.broadcast(:metrics, %{
          event: :database_stats_updated,
          database_count: persisted,
          collected_at: now
        })

      {:error, reason} ->
        Logger.warning("Database monitor failed: #{inspect(reason)}")
    end

    :ok
  end

  @doc """
  B-2612: point every `Database` row at the Patroni leader's server.

  `cluster` is a `Patroni.cluster/0` result. Only a QUORUM-CONFIRMED leader
  (`leader_view: true`) that maps to a known `Server` is written; anything
  else (unreachable, no majority, a leader name no server answers to) leaves
  the rows as they are rather than blanking them. Rows already pointing at the
  leader are not touched. Returns how many rows changed. Public for tests.
  """
  @spec record_primary({:ok, map()} | {:error, term()}) :: non_neg_integer()
  def record_primary(cluster) do
    with {:ok, servers} <- Ash.read(Server, authorize?: false),
         %{} = server <- leader_server(cluster, servers),
         {:ok, rows} <- Ash.read(Database, authorize?: false) do
      rows
      # B-4732: MariaDB rows keep their own primary story (SQL host
      # service), never the Patroni leader's.
      |> Enum.reject(&(&1.engine == :mariadb))
      |> Enum.reject(&(&1.primary_server_id == server.id))
      |> Enum.count(
        &match?(
          {:ok, _},
          Database.set_primary(&1, %{primary_server_id: server.id}, authorize?: false)
        )
      )
    else
      _ -> 0
    end
  end

  @doc """
  The `Server` the confirmed Patroni leader runs on (pure), or nil. The member
  name is tried first (members are named after their server), then the
  member's `host` IP against each server's WireGuard address.
  """
  @spec leader_server({:ok, map()} | {:error, term()}, [map()]) :: map() | nil
  def leader_server({:ok, %{leader_view: true, quorum: %{leader: leader}} = result}, servers) when is_binary(leader) do
    member = Enum.find(result[:members] || [], &(&1["member"] == leader)) || %{}

    Enum.find(servers, &(&1.name == leader)) ||
      Enum.find(
        servers,
        &(is_binary(member["host"]) and Topology.wireguard_ip(&1.name) == member["host"])
      )
  end

  def leader_server(_cluster, _servers), do: nil

  defp safe_cluster do
    Patroni.cluster()
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc """
  Destroy `Database` rows whose `name` is not in `live_names` (the current
  catalog scan). Returns the count pruned. Public for tests.
  """
  def prune_vanished(%MapSet{} = live_names) do
    case Ash.read(Database, authorize?: false) do
      {:ok, records} ->
        records
        # B-4732: the PG catalog scan must never prune MariaDB rows —
        # they are swept/pruned by mariadb_sweep/0 against their own hosts.
        |> Enum.reject(&(&1.engine == :mariadb))
        |> Enum.reject(&MapSet.member?(live_names, &1.name))
        |> Enum.map(fn rec ->
          case Ash.destroy(rec, authorize?: false) do
            :ok ->
              Logger.info("DatabaseMonitor: pruned vanished database #{inspect(rec.name)} (dropped from catalog)")

              :ok

            {:error, error} ->
              Logger.warning("DatabaseMonitor: failed to prune #{inspect(rec.name)}: #{inspect(error)}")

              :error
          end
        end)
        |> Enum.count(&(&1 == :ok))

      {:error, error} ->
        Logger.warning("DatabaseMonitor: prune read failed: #{inspect(error)}")
        0
    end
  end

  defp persist_database(db, _now) do
    name = db["name"]
    owner = db["owner"]
    size_mb = parse_int(db["size_mb"])

    connection_count =
      case PostgresMonitor.get_database_stats(name) do
        {:ok, stats} -> parse_int(stats["connection_count"])
        _ -> nil
      end

    replication_lag =
      case PostgresMonitor.get_replication_status() do
        {:ok, [rep | _]} ->
          # pg_stat_replication returns NULL lag columns when the replica is
          # fully caught up and idle. A row with NULL lag is "replica connected,
          # no lag", so treat it as 0. (Until the B-2252 pg_read_all_stats grant
          # these columns were ALWAYS NULL to ops_center's role, so this value
          # was never real before 2026-10-25.)
          parse_int(rep["replay_lag_seconds"]) || 0

        _ ->
          nil
      end

    attrs = %{
      name: name,
      owner: owner,
      size_mb: size_mb,
      connection_count: connection_count,
      replication_lag_seconds: replication_lag,
      status: :online
    }

    # Tier 1 monitoring foundation (proposal §5.1): emit replication-lag
    # telemetry for SLI E (DB write availability). Only emit when we
    # actually got a value back; nil means no replica is currently
    # streaming (could be standalone, could be lag too high to read).
    if not is_nil(replication_lag) do
      :telemetry.execute(
        [:ops_center, :database, :replication_lag],
        %{lag_seconds: replication_lag * 1.0},
        %{database_name: name}
      )
    end

    case Database.upsert_from_pg(attrs, authorize?: false) do
      {:ok, record} ->
        {:ok, record}

      {:error, error} ->
        Logger.warning("Failed to upsert database #{name}: #{inspect(error)}")
        {:error, error}
    end
  end

  # --- MariaDB sweep (B-4732) ---------------------------------------------
  # Mirrors the PG sweep against each configured MariaDB host. No hosts
  # configured → complete no-op (default installs stay PostgreSQL-only).

  defp mariadb_sweep do
    hosts = MariaDBAdmin.host_names()

    if hosts != [] do
      {live_names, any_ok} =
        Enum.reduce(hosts, {MapSet.new(), false}, fn server, {names, any_ok} ->
          case MariaDBAdmin.list_databases(server) do
            {:ok, databases} ->
              Enum.each(databases, &persist_mariadb_database/1)
              {MapSet.union(names, MapSet.new(databases, & &1["name"])), true}

            {:error, reason} ->
              Logger.warning("DatabaseMonitor: MariaDB sweep #{server} failed: #{inspect(reason)}")

              {names, any_ok}
          end
        end)

      # Only prune when at least one host answered — a full outage must
      # not read as "every database vanished" (same guard as the PG sweep).
      if any_ok, do: prune_mariadb_vanished(live_names)
    end

    :ok
  end

  defp persist_mariadb_database(db) do
    attrs = %{
      name: db["name"],
      owner: nil,
      size_mb: parse_int(db["size_mb"]),
      connection_count: parse_int(db["connection_count"]),
      status: :online
    }

    case Database.upsert_from_mariadb(attrs, authorize?: false) do
      {:ok, _record} ->
        :ok

      {:error, error} ->
        Logger.warning("Failed to upsert MariaDB database #{db["name"]}: #{inspect(error)}")
    end
  end

  defp prune_mariadb_vanished(live_names) do
    case Ash.read(Database, authorize?: false) do
      {:ok, records} ->
        records
        |> Enum.filter(&(&1.engine == :mariadb))
        |> Enum.reject(&MapSet.member?(live_names, &1.name))
        |> Enum.each(fn rec ->
          case Ash.destroy(rec, authorize?: false) do
            :ok ->
              Logger.info("DatabaseMonitor: pruned vanished MariaDB database #{inspect(rec.name)}")

            {:error, error} ->
              Logger.warning("DatabaseMonitor: failed to prune MariaDB #{inspect(rec.name)}: #{inspect(error)}")
          end
        end)

      {:error, error} ->
        Logger.warning("DatabaseMonitor: MariaDB prune read failed: #{inspect(error)}")
    end
  end

  defp parse_int(nil), do: nil
  defp parse_int(val) when is_integer(val), do: val
  defp parse_int(val) when is_float(val), do: round(val)

  defp parse_int(val) when is_binary(val) do
    case Integer.parse(val) do
      {int, _} -> int
      :error -> nil
    end
  end

  defp parse_int(%Decimal{} = val), do: Decimal.to_integer(val)
  defp parse_int(_), do: nil
end
