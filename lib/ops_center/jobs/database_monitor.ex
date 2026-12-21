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
  alias OpsCenter.Infrastructure.RedisAdmin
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

        # B-4732: SQL host-service (MySQL/MariaDB) and Redis sweeps, each with
        # its own hosts and rows; no-ops when none are configured.
        sweep_sql()
        sweep_redis()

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
      # Only PostgreSQL rows live on the Patroni cluster; host-service rows
      # (MySQL, MariaDB, Redis) keep their own story.
      |> Enum.reject(&(&1.engine != :postgresql))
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
        # The PG catalog scan prunes PostgreSQL rows only; host-service rows
        # are swept/pruned by sweep_sql/1 and sweep_redis/1.
        |> Enum.reject(&(&1.engine != :postgresql))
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

  @sql_engines [:mariadb, :mysql]

  @doc "Sweep the SQL host service into `Database` rows. Public for tests."
  def sweep_sql(admin \\ MariaDBAdmin) do
    hosts = admin.host_names()

    if hosts != [] do
      writable = admin.writable_hosts()
      replication = replication_summary(admin, hosts -- writable)

      {live, any_ok} =
        Enum.reduce(writable, {MapSet.new(), false}, fn server, {live, any_ok} ->
          engine = admin.engine(server)

          case admin.list_databases(server) do
            {:ok, databases} ->
              Enum.each(databases, &persist_sql_database(&1, server, engine, replication))
              {MapSet.union(live, MapSet.new(databases, &{engine, &1["name"]})), true}

            {:error, reason} ->
              Logger.warning("DatabaseMonitor: SQL sweep #{server} failed: #{inspect(reason)}")
              {live, any_ok}
          end
        end)

      # A full outage must not read as "every database vanished".
      if any_ok, do: prune_engine_rows(@sql_engines, live)
    end

    :ok
  end

  # --- SQL host-service sweep (MySQL / MariaDB) -----------------------------
  # Sizes and connections come from writable hosts only: replicas hold the
  # same databases through replication. Each row carries its host's engine;
  # replication lag and health come from the replicas.

  defp replication_summary(_admin, []), do: %{state: "none", lag: nil, replicas: []}

  defp replication_summary(admin, replicas) do
    statuses = Enum.map(replicas, &admin.replication_status/1)

    healthy? =
      Enum.all?(statuses, &match?({:ok, %{io_running: "Yes", sql_running: "Yes"}}, &1))

    lags = for {:ok, %{seconds_behind: n}} when is_integer(n) <- statuses, do: n

    %{
      state: if(healthy?, do: "ok", else: "broken"),
      lag: if(healthy? and lags != [], do: Enum.max(lags)),
      replicas: replicas
    }
  end

  defp persist_sql_database(db, server, engine, replication) do
    attrs = %{
      name: db["name"],
      engine: engine,
      owner: nil,
      size_mb: parse_int(db["size_mb"]),
      connection_count: parse_int(db["connection_count"]),
      replication_lag_seconds: replication.lag,
      metadata: %{
        "host" => server,
        "replicas" => replication.replicas,
        "replication" => replication.state
      },
      status: :online
    }

    case Database.upsert_from_mariadb(attrs, authorize?: false) do
      {:ok, _record} ->
        :ok

      {:error, error} ->
        Logger.warning("Failed to upsert #{engine} database #{db["name"]}: #{inspect(error)}")
    end
  end

  @redis_system_users ~w(default opscenter-admin opscenter-repl)

  @doc "Sweep the Redis host service into `Database` rows. Public for tests."
  def sweep_redis(admin \\ RedisAdmin) do
    hosts = admin.host_names()

    master =
      Enum.find(hosts, fn host ->
        match?({:ok, %{"role" => "master"}}, admin.info(host, "replication"))
      end)

    with master when is_binary(master) <- master,
         {:ok, users} <- admin.acl_users(master) do
      users = users -- @redis_system_users
      counts = redis_client_counts(admin, master)

      memory =
        case admin.info(master, "memory") do
          {:ok, %{"used_memory_human" => m}} -> String.trim(m)
          _ -> nil
        end

      Enum.each(users, fn user ->
        attrs = %{
          name: user,
          connection_count: Map.get(counts, user, 0),
          status: :online,
          metadata: %{"host" => master, "instance" => "shared", "instance_used_memory" => memory}
        }

        # --- Redis sweep -------------------------------------------------------------
        # One row per project ACL user on the master. The instance is shared and keys
        # are not prefixed per user, so a row has connections but no size.

        case Database.upsert_from_redis(attrs, authorize?: false) do
          {:ok, _} ->
            :ok

          {:error, error} ->
            Logger.warning("Failed to upsert Redis user #{user}: #{inspect(error)}")
        end
      end)

      prune_engine_rows([:redis], MapSet.new(users, &{:redis, &1}))
    else
      nil ->
        :ok

      {:error, reason} ->
        Logger.warning("DatabaseMonitor: Redis sweep failed: #{inspect(reason)}")
    end

    :ok
  end

  defp redis_client_counts(admin, master) do
    case admin.command(master, ["CLIENT", "LIST"]) do
      {:ok, list} when is_binary(list) ->
        list
        |> String.split("\n", trim: true)
        |> Enum.flat_map(fn line ->
          case Regex.run(~r/(?:^| )user=(\S+)/, line) do
            [_, user] -> [user]
            _ -> []
          end
        end)
        |> Enum.frequencies()

      _ ->
        %{}
    end
  end

  # Destroy rows of `engines` whose {engine, name} is not in `live`.
  defp prune_engine_rows(engines, live) do
    case Ash.read(Database, authorize?: false) do
      {:ok, records} ->
        records
        |> Enum.filter(&(&1.engine in engines))
        |> Enum.reject(&MapSet.member?(live, {&1.engine, &1.name}))
        |> Enum.each(fn rec ->
          case Ash.destroy(rec, authorize?: false) do
            :ok ->
              Logger.info("DatabaseMonitor: pruned vanished #{rec.engine} datastore #{inspect(rec.name)}")

            {:error, error} ->
              Logger.warning("DatabaseMonitor: failed to prune #{inspect(rec.name)}: #{inspect(error)}")
          end
        end)

      {:error, error} ->
        Logger.warning("DatabaseMonitor: prune read failed: #{inspect(error)}")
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

  # MySQL returns sizes as fractional Decimals (SUM/1024/1024); round, don't
  # demand an exact integer.
  defp parse_int(%Decimal{} = val), do: val |> Decimal.round(0, :half_up) |> Decimal.to_integer()
  defp parse_int(_), do: nil
end
