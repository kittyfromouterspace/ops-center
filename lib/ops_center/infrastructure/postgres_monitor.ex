defmodule OpsCenter.Infrastructure.PostgresMonitor do
  @moduledoc """
  Monitors PostgreSQL databases by querying system catalogs.
  Uses the application's Repo connection to query the target database server.
  """

  alias OpsCenter.Repo

  def list_databases do
    query = """
    SELECT d.datname as name,
           pg_catalog.pg_get_userbyid(d.datdba) as owner,
           pg_catalog.pg_database_size(d.datname) / 1024 / 1024 as size_mb
    FROM pg_catalog.pg_database d
    WHERE d.datistemplate = false
    ORDER BY d.datname
    """

    case Repo.query(query) do
      {:ok, %{rows: rows, columns: columns}} ->
        {:ok, Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def get_database_stats(db_name) do
    query = """
    SELECT datname,
           numbackends as connection_count,
           xact_commit as commits,
           xact_rollback as rollbacks,
           blks_read,
           blks_hit,
           tup_returned,
           tup_fetched,
           tup_inserted,
           tup_updated,
           tup_deleted,
           conflicts,
           deadlocks
    FROM pg_stat_database
    WHERE datname = $1
    """

    case Repo.query(query, [db_name]) do
      {:ok, %{rows: [row], columns: columns}} ->
        {:ok, columns |> Enum.zip(row) |> Map.new()}

      {:ok, %{rows: []}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def get_connections(db_name) do
    query = """
    SELECT pid, usename, client_addr::text, state, query,
           backend_start, query_start, state_change
    FROM pg_stat_activity
    WHERE datname = $1
    ORDER BY backend_start DESC
    LIMIT 50
    """

    case Repo.query(query, [db_name]) do
      {:ok, %{rows: rows, columns: columns}} ->
        {:ok, Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `write_lag`/`replay_lag` are already INTERVALS. The old `now() - replay_lag`
  # turned one into a timestamp, so its epoch read as ~56 years of lag. That stayed
  # hidden while ops_center's role saw these columns as NULL (no
  # `pg_read_all_stats`); the B-2252 grant made them visible and
  # PatroniLeaderAbsent paged on 2026-10-25.
  @lag_seconds_sql "EXTRACT(EPOCH FROM replay_lag)::integer"
  @write_lag_seconds_sql "EXTRACT(EPOCH FROM write_lag)::integer"

  @primary_replication_sql """
  SELECT client_addr::text, state, sent_lsn::text, write_lsn::text,
         flush_lsn::text, replay_lsn::text,
         #{@write_lag_seconds_sql} as write_lag_seconds,
         #{@lag_seconds_sql} as replay_lag_seconds
  FROM pg_stat_replication
  """

  @doc false
  # Exposed for the regression test: the replay-lag expression, in seconds.
  def replay_lag_seconds_sql, do: @lag_seconds_sql

  def get_replication_status do
    # pg_stat_replication only has rows on the primary.
    # If we're on a replica, fall back to pg_stat_wal_receiver.
    case Repo.query("SELECT pg_is_in_recovery()") do
      {:ok, %{rows: [[true]]}} ->
        query = """
        SELECT conninfo, status,
               EXTRACT(EPOCH FROM (now() - last_msg_send_time))::integer as replay_lag_seconds
        FROM pg_stat_wal_receiver
        """

        case Repo.query(query) do
          {:ok, %{rows: rows, columns: columns}} ->
            {:ok, Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)}

          {:error, reason} ->
            {:error, reason}
        end

      {:ok, %{rows: [[false]]}} ->
        case Repo.query(@primary_replication_sql) do
          {:ok, %{rows: rows, columns: columns}} ->
            {:ok, Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def get_table_sizes(db_name) do
    # First verify we're connected to the requested database
    case Repo.query("SELECT current_database()") do
      {:ok, %{rows: [[^db_name]]}} ->
        query_table_sizes()

      {:ok, %{rows: [[other_db]]}} ->
        {:error, {:wrong_database, expected: db_name, connected_to: other_db}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp query_table_sizes do
    query = """
    SELECT schemaname, tablename,
           pg_total_relation_size(schemaname || '.' || tablename) as total_bytes,
           pg_relation_size(schemaname || '.' || tablename) as table_bytes,
           pg_indexes_size(schemaname || '.' || tablename) as index_bytes
    FROM pg_tables
    WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
    ORDER BY pg_total_relation_size(schemaname || '.' || tablename) DESC
    LIMIT 50
    """

    case Repo.query(query) do
      {:ok, %{rows: rows, columns: columns}} ->
        {:ok, Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # B-054: fetch server-wide max_connections setting.
  def get_max_connections do
    query =
      "SELECT setting::int AS max_connections FROM pg_settings WHERE name = 'max_connections'"

    case Repo.query(query) do
      {:ok, %{rows: [[max] | _]}} -> {:ok, max}
      {:error, reason} -> {:error, reason}
    end
  end

  # B-054: query PgBouncer admin for pool stats.
  # Returns a list of maps with :database, :cl_active, :cl_waiting, :sv_active, :maxwait.
  def get_pgbouncer_pool_stats do
    # PgBouncer admin runs on the pgbouncer database at port 6432.
    # We use a dedicated short-lived connection to avoid interfering
    # with the main app pool.
    pgbouncer_url =
      System.get_env("PGBOUNCER_ADMIN_URL") ||
        (System.get_env("DATABASE_URL") || "ecto://localhost/ops_center")
        |> String.replace(~r|/ops_center.*$|, "/pgbouncer")
        |> String.replace(~r|:\d+@|, fn match ->
          String.replace(match, ~r/:\d+/, ":6432")
        end)

    {:ok, pid} = Postgrex.start_link(url: pgbouncer_url)

    result =
      case Postgrex.query(pid, "SHOW POOLS;", []) do
        {:ok, %{rows: rows, columns: columns}} ->
          rows
          |> Enum.map(fn row -> columns |> Enum.zip(row) |> Map.new() end)
          |> then(&{:ok, &1})

        {:error, reason} ->
          {:error, reason}
      end

    GenServer.stop(pid)
    result
  rescue
    _ -> {:error, :pgbouncer_unreachable}
  end

  # B-054: query Patroni data directory disk usage via node_exporter.
  # Falls back to root mountpoint if /var/lib/postgresql isn't separate.
  def get_patroni_disk_pct do
    # /var/lib/postgresql/data is typically on the root partition in our
    # the hosting provider setup. Query the root mountpoint via simple df.
    {result, 0} = System.cmd("df", ["--output=pcent", "/var/lib/postgresql"])
    lines = String.split(result, "\n", trim: true)

    case lines do
      [_, pct | _] ->
        case Integer.parse(String.trim(pct, "%")) do
          {num, _} -> {:ok, num}
          :error -> {:error, :parse_failed}
        end

      _ ->
        {:error, :no_output}
    end
  rescue
    _ -> {:error, :df_failed}
  end
end
