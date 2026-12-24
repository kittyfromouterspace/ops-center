defmodule OpsCenter.Infrastructure.MariaDBRefresh do
  @moduledoc """
  B-5264: the MySQL/MariaDB primitives of a refresh of test from live
  (`OpsCenter.Environments.RefreshDb`). Uses the data hosts' admin
  connections (`MariaDBAdmin.host_config/1`) and the client tools on the
  control-plane host, like `MariaDBAdmin.seed_replica/3`.

  Every step replicates like any other write (no `sql_log_bin = 0`): a
  replica that skipped the load but saw the updates or the swap would stop
  replicating. Replicas already hold live's data, so nothing new is exposed.

  Names reaching SQL are checked against `[A-Za-z0-9_]` and quoted; the
  anonymisation key and fixed values are parameters. Passwords go to the
  client tools through the environment, never the command line.
  """

  @behaviour OpsCenter.Environments.RefreshDb

  alias OpsCenter.Infrastructure.DatabaseProvisioner
  alias OpsCenter.Infrastructure.MariaDBAdmin

  @ident ~r/\A[A-Za-z0-9_]{1,64}\z/
  @timeout 600_000

  @impl true
  def dialect, do: :mysql

  @impl true
  def home_server(project), do: DatabaseProvisioner.home_server(project, MariaDBAdmin.writable_hosts())

  # A replica that is running and caught up is the source, so live's
  # primary carries no dump load; else live's home host.
  @impl true
  def source_server(live) do
    with {:ok, home} <- home_server(live) do
      statuses =
        Map.new(MariaDBAdmin.host_names() -- [home], &{&1, MariaDBAdmin.replication_status(&1)})

      {:ok, pick_source(home, statuses, live.target_servers || [])}
    end
  end

  @doc """
  The dump source among `statuses` (host => `replication_status/1` result):
  a running replica less than a minute behind, preferring one of live's own
  servers over others (a small db voter in a group, B-31); else `home`.
  """
  @spec pick_source(String.t(), %{String.t() => term()}, [String.t()]) :: String.t()
  def pick_source(home, statuses, preferred) do
    statuses
    |> Enum.filter(fn {host, status} -> host != home and caught_up?(status) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort_by(&{&1 not in preferred, &1})
    |> List.first(home)
  end

  defp caught_up?({:ok, %{io_running: "Yes", sql_running: "Yes", seconds_behind: lag}}), do: is_integer(lag) and lag < 60

  defp caught_up?(_), do: false

  @impl true
  def unsupported_objects(server, db) do
    with :ok <- ident(db) do
      sql = """
      SELECT CONCAT('view ', TABLE_NAME) AS o FROM information_schema.VIEWS WHERE TABLE_SCHEMA = ?
      UNION ALL SELECT CONCAT(LOWER(ROUTINE_TYPE), ' ', ROUTINE_NAME) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = ?
      UNION ALL SELECT CONCAT('trigger ', TRIGGER_NAME) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = ?
      UNION ALL SELECT CONCAT('event ', EVENT_NAME) FROM information_schema.EVENTS WHERE EVENT_SCHEMA = ?
      """

      with {:ok, rows} <- query(server, nil, sql, [db, db, db, db]),
           do: {:ok, Enum.map(rows, &hd/1)}
    end
  end

  # sobelow_skip ["CI.System"]
  #
  # The tool path is resolved by System.find_executable/1 from fixed names;
  # arguments go as a list; the database name is validated.
  @impl true
  def dump(server, db, path) do
    with :ok <- ident(db),
         {:ok, cfg} <- MariaDBAdmin.host_config(server),
         {:ok, bin} <- tool(["mariadb-dump", "mysqldump"]) do
      args =
        conn_args(cfg) ++
          [
            "--single-transaction",
            "--skip-lock-tables",
            "--no-tablespaces",
            "--skip-triggers",
            "--skip-routines",
            "--skip-events",
            "--result-file=#{path}",
            "--",
            db
          ]

      case System.cmd(bin, args,
             env: [{"MYSQL_PWD", cfg["password"] || ""}],
             stderr_to_stdout: true
           ) do
        {_, 0} -> :ok
        {out, status} -> {:error, {:dump_failed, status, tail(out)}}
      end
    end
  end

  @impl true
  def create_database(server, name) do
    with :ok <- ident(name),
         {:ok, _} <- query(server, nil, "CREATE DATABASE #{q(name)}", []),
         do: :ok
  end

  # sobelow_skip ["CI.System"]
  #
  # As dump/3: fixed tool names, list arguments, validated name.
  @impl true
  def load(server, db, path) do
    with :ok <- ident(db),
         {:ok, cfg} <- MariaDBAdmin.host_config(server),
         {:ok, bin} <- tool(["mariadb", "mysql"]) do
      args = conn_args(cfg) ++ ["--database=#{db}", "-e", "SOURCE #{path}"]

      case System.cmd(bin, args,
             env: [{"MYSQL_PWD", cfg["password"] || ""}],
             stderr_to_stdout: true
           ) do
        {_, 0} -> :ok
        {out, status} -> {:error, {:load_failed, status, tail(out)}}
      end
    end
  end

  @impl true
  def columns(server, db) do
    with :ok <- ident(db) do
      sql = """
      SELECT c.TABLE_NAME, c.COLUMN_NAME, c.DATA_TYPE, c.IS_NULLABLE, c.CHARACTER_MAXIMUM_LENGTH
      FROM information_schema.COLUMNS c
      JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME
      WHERE c.TABLE_SCHEMA = ? AND t.TABLE_TYPE = 'BASE TABLE'
      ORDER BY c.TABLE_NAME, c.ORDINAL_POSITION
      """

      with {:ok, rows} <- query(server, nil, sql, [db]) do
        {:ok,
         Enum.map(rows, fn [t, c, d, n, len] ->
           %{table: t, column: c, data_type: d, nullable: n == "YES", max_length: max_len(len)}
         end)}
      end
    end
  end

  @impl true
  def apply(server, db, key, plan) do
    with :ok <- ident(db) do
      with_conn(server, db, fn conn ->
        with {:ok, _} <- MyXQL.query(conn, OpsCenter.Anonymise.Sql.set_key(), [key]),
             :ok <- each(conn, Enum.map(plan.truncates, &{&1, []})) do
          conn
          |> MyXQL.transaction(fn c ->
            case each(c, plan.updates) do
              :ok -> :ok
              {:error, e} -> MyXQL.rollback(c, e)
            end
          end)
          |> case do
            {:ok, :ok} -> :ok
            {:error, e} -> {:error, e}
          end
        end
      end)
    end
  end

  @impl true
  def counts(server, db, queries) do
    with :ok <- ident(db) do
      with_conn(server, db, fn conn ->
        queries
        |> Enum.reduce_while({:ok, []}, fn %{label: label, sql: sql}, {:ok, acc} ->
          case MyXQL.query(conn, sql, [], timeout: @timeout) do
            {:ok, %{rows: [[n]]}} -> {:cont, {:ok, [%{label: label, n: n} | acc]}}
            {:error, e} -> {:halt, {:error, {label, Exception.message(e)}}}
          end
        end)
        |> case do
          {:ok, list} -> {:ok, Enum.reverse(list)}
          error -> error
        end
      end)
    end
  end

  @impl true
  def swap(server, target, scratch, old) do
    with :ok <- ident(target),
         :ok <- ident(scratch),
         :ok <- ident(old),
         {:ok, current} <- tables(server, target),
         {:ok, incoming} <- tables(server, scratch),
         {:ok, _} <- query(server, nil, "CREATE DATABASE #{q(old)}", []) do
      renames =
        Enum.map(current, &"#{q(target)}.#{q(&1)} TO #{q(old)}.#{q(&1)}") ++
          Enum.map(incoming, &"#{q(scratch)}.#{q(&1)} TO #{q(target)}.#{q(&1)}")

      # One RENAME TABLE statement is atomic: test sees its old tables or
      # the new ones, never a mix.
      rename = "RENAME TABLE " <> Enum.join(renames, ", ")

      with_conn(server, nil, fn conn ->
        with {:ok, _} <- MyXQL.query(conn, "SET FOREIGN_KEY_CHECKS = 0"),
             {:ok, _} <- MyXQL.query(conn, rename, [], timeout: @timeout) do
          :ok
        else
          {:error, e} -> {:error, Exception.message(e)}
        end
      end)
    end
  end

  @impl true
  def drop(server, name) do
    with :ok <- ident(name),
         {:ok, _} <- query(server, nil, "DROP DATABASE IF EXISTS #{q(name)}", []),
         do: :ok
  end

  # --- plumbing ----------------------------------------------------------------

  defp tables(server, db) do
    with {:ok, rows} <-
           query(
             server,
             nil,
             "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = ? AND TABLE_TYPE = 'BASE TABLE'",
             [db]
           ),
         do: {:ok, Enum.map(rows, &hd/1)}
  end

  defp each(conn, statements) do
    Enum.reduce_while(statements, :ok, fn {sql, params}, :ok ->
      case MyXQL.query(conn, sql, params, timeout: @timeout) do
        {:ok, _} -> {:cont, :ok}
        {:error, e} -> {:halt, {:error, Exception.message(e)}}
      end
    end)
  end

  defp query(server, db, sql, params) do
    with_conn(server, db, fn conn ->
      case MyXQL.query(conn, sql, params, timeout: @timeout) do
        {:ok, %{rows: rows}} -> {:ok, rows || []}
        {:error, e} -> {:error, Exception.message(e)}
      end
    end)
  end

  defp with_conn(server, db, fun) do
    with {:ok, cfg} <- MariaDBAdmin.host_config(server) do
      opts = [
        hostname: cfg["host"] || "127.0.0.1",
        port: cfg["port"] || 3306,
        username: cfg["user"] || "root",
        password: cfg["password"] || "",
        database: db,
        connect_timeout: 5_000,
        timeout: @timeout
      ]

      case MyXQL.start_link(opts) do
        {:ok, conn} ->
          try do
            fun.(conn)
          after
            GenServer.stop(conn)
          end

        {:error, reason} ->
          {:error, {:connect, reason |> inspect() |> String.slice(0, 200)}}
      end
    end
  end

  # The tools print warnings first and the error last.
  defp tail(out), do: out |> String.trim() |> String.slice(-300, 300)

  defp conn_args(cfg) do
    [
      "--host=#{cfg["host"] || "127.0.0.1"}",
      "--port=#{cfg["port"] || 3306}",
      "--user=#{cfg["user"] || "root"}"
    ]
  end

  defp tool(names) do
    case Enum.find_value(names, &System.find_executable/1) do
      nil -> {:error, :client_tools_missing}
      path -> {:ok, path}
    end
  end

  defp ident(name) when is_binary(name), do: if(Regex.match?(@ident, name), do: :ok, else: {:error, :invalid_identifier})

  defp ident(_), do: {:error, :invalid_identifier}

  defp q(name), do: "`" <> name <> "`"

  defp max_len(nil), do: nil
  defp max_len(n) when is_integer(n), do: n

  defp max_len(n),
    do:
      n
      |> to_string()
      |> Integer.parse()
      |> then(fn
        {i, _} -> i
        :error -> nil
      end)
end
