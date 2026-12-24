defmodule OpsCenter.Infrastructure.MariaDBAdmin do
  @moduledoc """
  MariaDB admin client for the host-managed MariaDB service (B-4732).

  Hosts and credentials come from `config :ops_center, :mariadb_hosts`
  (env `MARIADB_HOSTS_JSON` in runtime.exs):

      %{"compute1" => %{"host" => "172.20.1.1", "port" => 3306,
                        "user" => "root", "password" => "…"}}
  """

  @identifier_regex ~r/^[A-Za-z0-9_]+$/
  @password_regex ~r/^[A-Za-z0-9_\-\+\/=]+$/

  @doc "Configured MariaDB hosts: `%{server_name => conn_config}`."
  @spec hosts() :: map()
  def hosts, do: Application.get_env(:ops_center, :mariadb_hosts, %{})

  @doc "Connection config for one server, or an error when unconfigured."
  @spec host_config(String.t()) :: {:ok, map()} | {:error, :no_mariadb_host}
  def host_config(server) do
    case Map.fetch(hosts(), server) do
      {:ok, cfg} -> {:ok, cfg}
      :error -> {:error, :no_mariadb_host}
    end
  end

  @doc "Configured server names (sorted, deterministic)."
  @spec host_names() :: [String.t()]
  def host_names, do: hosts() |> Map.keys() |> Enum.sort()

  # B-5086: a host is MariaDB unless its config says `"engine" => "mysql"`
  # (MySQL 8.4). Database/user SQL is shared; replication SQL differs.
  defp mysql?(cfg), do: cfg["engine"] == "mysql"

  @doc """
  Configured hosts that take writes: they answer, replicate from nobody and
  have `read_only` off. Database DDL goes only here; replicas hold the same
  databases through replication. Sorted; unreachable hosts are left out.
  """
  @spec writable_hosts() :: [String.t()]
  def writable_hosts do
    Enum.filter(host_names(), fn server ->
      with {:ok, nil} <- replication_status(server),
           {:ok, cfg} <- host_config(server),
           {:ok, [%{"ro" => ro} | _]} <- query(cfg, "SELECT @@GLOBAL.read_only AS ro") do
        to_string(ro) == "0"
      else
        _ -> false
      end
    end)
  end

  @doc "The engine a configured host runs: `:mysql` when its config says so, else `:mariadb`."
  @spec engine(String.t()) :: :mysql | :mariadb
  def engine(server) do
    case host_config(server) do
      {:ok, cfg} -> if mysql?(cfg), do: :mysql, else: :mariadb
      _ -> :mariadb
    end
  end

  @spec ping(String.t()) :: :ok | {:error, term()}
  def ping(server) do
    with {:ok, cfg} <- host_config(server),
         {:ok, _} <- query(cfg, "SELECT 1") do
      :ok
    end
  end

  @doc """
  Non-system databases with sizes + connection counts, as
  `[%{"name" => _, "size_mb" => _, "connection_count" => _}]`
  (the shape DatabaseMonitor's MariaDB sweep upserts).
  """
  @spec list_databases(String.t()) ::
          {:ok, [map()]} | {:error, term()}
  def list_databases(server) do
    with {:ok, cfg} <- host_config(server),
         {:ok, rows} <-
           query(
             cfg,
             """
             SELECT s.SCHEMA_NAME AS name,
                    COALESCE(SUM(t.DATA_LENGTH + t.INDEX_LENGTH), 0) / 1024 / 1024 AS size_mb
             FROM information_schema.SCHEMATA s
             LEFT JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = s.SCHEMA_NAME
             WHERE s.SCHEMA_NAME NOT IN ('mysql', 'sys', 'information_schema', 'performance_schema')
             GROUP BY s.SCHEMA_NAME
             ORDER BY s.SCHEMA_NAME
             """
           ) do
      Enum.reduce(rows, {:ok, []}, fn row, {:ok, acc} ->
        case connection_count(cfg, row["name"]) do
          {:ok, count} ->
            {:ok,
             acc ++
               [
                 %{
                   "name" => row["name"],
                   "size_mb" => row["size_mb"],
                   "connection_count" => count
                 }
               ]}

          {:error, _} = error ->
            error
        end
      end)
    end
  end

  defp connection_count(cfg, db) do
    case query(cfg, "SELECT COUNT(*) AS c FROM information_schema.PROCESSLIST WHERE DB = ?", [db]) do
      {:ok, [%{"c" => count} | _]} -> {:ok, count}
      {:ok, []} -> {:ok, 0}
      {:error, _} = error -> error
    end
  end

  @doc """
  B-5263: the columns of one database, read-only from information_schema:
  `[%{table, column, data_type}]`, in table and column order. Views are
  left out (they hold no data of their own).
  """
  @spec columns(String.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def columns(server, database) do
    with {:ok, cfg} <- host_config(server),
         {:ok, rows} <-
           query(
             cfg,
             """
             SELECT c.TABLE_NAME AS t, c.COLUMN_NAME AS c, c.DATA_TYPE AS d
             FROM information_schema.COLUMNS c
             JOIN information_schema.TABLES tb
               ON tb.TABLE_SCHEMA = c.TABLE_SCHEMA AND tb.TABLE_NAME = c.TABLE_NAME
             WHERE c.TABLE_SCHEMA = ? AND tb.TABLE_TYPE = 'BASE TABLE'
             ORDER BY c.TABLE_NAME, c.ORDINAL_POSITION
             """,
             [database]
           ) do
      {:ok, Enum.map(rows, &%{table: &1["t"], column: &1["c"], data_type: &1["d"]})}
    end
  end

  @doc """
  Idempotently create a database + app user (+ optional read-only user).
  Identifiers are validated, passwords must be in the safe generated
  alphabet (they are interpolated as literals — parameterised DDL is
  not portable across MariaDB versions for CREATE USER … IDENTIFIED BY).
  """
  @spec create_database(String.t(), String.t(), String.t(), String.t(), String.t() | nil) ::
          :ok | {:error, term()}
  def create_database(server, database, user, password, ro_password \\ nil) do
    with {:ok, cfg} <- host_config(server),
         :ok <- validate_identifier(database),
         :ok <- validate_identifier(user),
         :ok <- validate_password(password),
         :ok <-
           run(
             cfg,
             "CREATE DATABASE IF NOT EXISTS `#{database}` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci"
           ),
         :ok <- run(cfg, "CREATE USER IF NOT EXISTS '#{user}'@'%' IDENTIFIED BY '#{password}'"),
         :ok <- run(cfg, "GRANT ALL PRIVILEGES ON `#{database}`.* TO '#{user}'@'%'") do
      create_ro_user(cfg, database, user, ro_password)
    end
  end

  defp create_ro_user(_cfg, _db, _user, nil), do: :ok

  defp create_ro_user(cfg, database, user, ro_password) do
    ro_user = user <> "_ro"

    with :ok <- validate_identifier(ro_user),
         :ok <- validate_password(ro_password),
         :ok <-
           run(cfg, "CREATE USER IF NOT EXISTS '#{ro_user}'@'%' IDENTIFIED BY '#{ro_password}'") do
      run(cfg, "GRANT SELECT ON `#{database}`.* TO '#{ro_user}'@'%'")
    end
  end

  @doc "Drop a database and its app + ro users (idempotent)."
  @spec drop_database(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def drop_database(server, database, user) do
    with {:ok, cfg} <- host_config(server),
         :ok <- validate_identifier(database),
         :ok <- validate_identifier(user),
         :ok <- run(cfg, "DROP DATABASE IF EXISTS `#{database}`"),
         :ok <- run(cfg, "DROP USER IF EXISTS '#{user}'@'%'") do
      run(cfg, "DROP USER IF EXISTS '#{user}_ro'@'%'")
    end
  end

  @doc "Rotate a user's password (ALTER USER … IDENTIFIED BY)."
  @spec rotate_password(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def rotate_password(server, user, password) do
    with {:ok, cfg} <- host_config(server),
         :ok <- validate_identifier(user),
         :ok <- validate_password(password) do
      run(cfg, "ALTER USER '#{user}'@'%' IDENTIFIED BY '#{password}'")
    end
  end

  # --- replication (B-4732 follow-up) ----------------------------------------
  #
  # Bootstrap/promotion procedure proven live against podman MariaDB 11.8
  # (see docs/profiles.md "Dataplane replication + failover proofs"): seed
  # the replica from a dump taken under FLUSH TABLES WITH READ LOCK,
  # load it with sql_log_bin=0 after RESET MASTER (else ERROR 1947 GTID
  # conflict), set gtid_slave_pos to the captured @@gtid_current_pos, then
  # CHANGE MASTER … MASTER_USE_GTID=slave_pos. Promotion is STOP SLAVE +
  # RESET SLAVE ALL after fencing the old primary; rejoining the old
  # primary needs errant-GTID reconciliation (operator runbook step).

  @system_schemas "'mysql', 'sys', 'information_schema', 'performance_schema'"

  @gtid_pos_regex ~r/^\d+-\d+-\d+$/
  @repl_host_regex ~r/^[A-Za-z0-9.\-]+$/

  @doc "Idempotently ensure the replication user exists on a primary."
  @spec ensure_replication_user(String.t(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def ensure_replication_user(server, user, password) do
    with {:ok, cfg} <- host_config(server),
         :ok <- validate_identifier(user),
         :ok <- validate_password(password),
         :ok <- run(cfg, "CREATE USER IF NOT EXISTS '#{user}'@'%' IDENTIFIED BY '#{password}'") do
      run(cfg, "GRANT REPLICATION SLAVE ON *.* TO '#{user}'@'%'")
    end
  end

  @doc "Current GTID position (`nil` before the first GTID transaction)."
  @spec current_gtid_pos(String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  def current_gtid_pos(server) do
    sql =
      fn cfg ->
        if mysql?(cfg),
          do: "SELECT @@GLOBAL.gtid_executed AS pos",
          else: "SELECT @@gtid_current_pos AS pos"
      end

    with {:ok, cfg} <- host_config(server),
         {:ok, rows} <- query(cfg, sql.(cfg)) do
      {:ok, rows |> List.first() |> get_pos("pos")}
    end
  end

  @doc """
  Replication status of a replica: `{:ok, nil}` when no replication is
  configured, else IO/SQL thread state + GTID/error detail.
  """
  @spec replication_status(String.t()) :: {:ok, map() | nil} | {:error, term()}
  def replication_status(server) do
    with {:ok, cfg} <- host_config(server) do
      if mysql?(cfg), do: mysql_replication_status(cfg), else: mariadb_replication_status(cfg)
    end
  end

  defp mariadb_replication_status(cfg) do
    case query(cfg, "SHOW SLAVE STATUS") do
      {:ok, []} -> {:ok, nil}
      {:ok, [row | _]} -> mariadb_status(row)
      {:error, _} = error -> error
    end
  end

  defp mysql_replication_status(cfg) do
    with {:ok, rows} <- query(cfg, "SHOW REPLICA STATUS"),
         {:ok, self} <- group_self(cfg) do
      mysql_replication(rows, self)
    end
  end

  @group_self_sql """
  SELECT m.MEMBER_STATE AS state, m.MEMBER_ROLE AS role,
         s.COUNT_TRANSACTIONS_REMOTE_IN_APPLIER_QUEUE AS queue
  FROM performance_schema.replication_group_members m
  LEFT JOIN performance_schema.replication_group_member_stats s ON s.MEMBER_ID = m.MEMBER_ID
  WHERE m.MEMBER_ID = @@server_uuid
  """

  # B-31: this host's own row in the group view, or nil outside a group.
  defp group_self(cfg) do
    case query(cfg, @group_self_sql) do
      {:ok, [row | _]} -> {:ok, %{state: row["state"], role: row["role"], queue: row["queue"]}}
      {:ok, []} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  @doc """
  B-31: replication state of a MySQL host from its `SHOW REPLICA STATUS`
  rows and its own row in the Group Replication view (nil outside a group).

  Group Replication's channels (`group_replication_*`) are not async
  replication and are ignored. An async channel wins. In a group, the
  primary replicates from nobody (`{:ok, nil}`, so it is the writable host);
  a secondary is a replica that is healthy while it is ONLINE. Lag is 0 with
  an empty applier queue and unknown (nil) otherwise.
  """
  @spec mysql_replication([map()], map() | nil) :: {:ok, map() | nil}
  def mysql_replication(rows, group_self) do
    async =
      Enum.reject(rows, &String.starts_with?(to_string(&1["Channel_Name"]), "group_replication_"))

    case {async, group_self} do
      {[row | _], _} -> {:ok, mysql_status(row)}
      {[], nil} -> {:ok, nil}
      {[], %{state: "ONLINE", role: "PRIMARY"}} -> {:ok, nil}
      {[], %{state: state} = member} -> {:ok, group_member_status(state, member[:queue])}
    end
  end

  defp group_member_status("ONLINE", queue) do
    %{
      io_running: "Yes",
      sql_running: "Yes",
      using_gtid: "Yes",
      gtid_io_pos: nil,
      last_io_error: nil,
      last_sql_error: nil,
      seconds_behind: if(queue in [0, "0"], do: 0),
      group: true
    }
  end

  defp group_member_status(state, _queue) do
    %{
      io_running: "No",
      sql_running: "No",
      using_gtid: "Yes",
      gtid_io_pos: nil,
      last_io_error: "group member state #{state}",
      last_sql_error: nil,
      seconds_behind: nil,
      group: true
    }
  end

  @doc """
  B-31: the Group Replication view of one host: every member it knows, with
  state (ONLINE, RECOVERING, UNREACHABLE, ERROR, OFFLINE) and role. Empty
  when the host is in no group (an async or single host).
  """
  @spec group_members(String.t()) :: {:ok, [map()]} | {:error, term()}
  def group_members(server) do
    with {:ok, cfg} <- host_config(server),
         {:ok, rows} <-
           query(
             cfg,
             "SELECT MEMBER_ID, MEMBER_HOST, MEMBER_PORT, MEMBER_STATE, MEMBER_ROLE " <>
               "FROM performance_schema.replication_group_members WHERE MEMBER_STATE <> 'OFFLINE'"
           ) do
      {:ok, parse_group_members(rows)}
    end
  end

  # B-45: tables Group Replication refuses writes to. The same query is in
  # roles/mariadb/files/opscenter-mysql-group (UNFIT_SQL).
  @unfit_sql "SELECT CONCAT(t.TABLE_SCHEMA,'.',t.TABLE_NAME,':'," <>
               "IF(t.ENGINE<>'InnoDB',CONCAT('engine_',t.ENGINE),'no_primary_key')) AS entry " <>
               "FROM information_schema.TABLES t WHERE t.TABLE_TYPE='BASE TABLE' " <>
               "AND t.TABLE_SCHEMA NOT IN ('mysql','sys','information_schema','performance_schema') " <>
               "AND (t.ENGINE<>'InnoDB' OR NOT EXISTS (SELECT 1 FROM information_schema.STATISTICS s " <>
               "WHERE s.TABLE_SCHEMA=t.TABLE_SCHEMA AND s.TABLE_NAME=t.TABLE_NAME AND s.NON_UNIQUE=0 " <>
               "GROUP BY s.INDEX_NAME HAVING SUM(s.NULLABLE='YES')=0)) ORDER BY 1"

  @doc """
  B-45: the tables a MySQL group cannot replicate, as `"db.table:reason"`
  (`no_primary_key` or `engine_<ENGINE>`). Group Replication needs InnoDB and
  a primary key or a unique key over NOT NULL columns.
  """
  @spec unfit_tables(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def unfit_tables(server) do
    with {:ok, cfg} <- host_config(server),
         {:ok, rows} <- query(cfg, @unfit_sql) do
      {:ok, Enum.map(rows, & &1["entry"])}
    end
  end

  @doc false
  @spec parse_group_members([map()]) :: [map()]
  def parse_group_members(rows) do
    Enum.map(rows, fn row ->
      %{
        uuid: row["MEMBER_ID"],
        host: row["MEMBER_HOST"],
        port: row["MEMBER_PORT"],
        state: row["MEMBER_STATE"],
        role: row["MEMBER_ROLE"]
      }
    end)
  end

  defp mysql_status(row) do
    %{
      io_running: row["Replica_IO_Running"],
      sql_running: row["Replica_SQL_Running"],
      using_gtid: if(to_string(row["Auto_Position"]) == "1", do: "Yes", else: "No"),
      gtid_io_pos: row["Retrieved_Gtid_Set"],
      last_io_error: row["Last_IO_Error"],
      last_sql_error: row["Last_SQL_Error"],
      seconds_behind: lag(row["Seconds_Behind_Source"])
    }
  end

  # NULL while the SQL thread is stopped: unknown, not zero.
  defp lag(nil), do: nil
  defp lag(n) when is_integer(n), do: n

  defp lag(n) do
    case n |> to_string() |> Integer.parse() do
      {i, _} -> i
      :error -> nil
    end
  end

  defp mariadb_status(row) do
    {:ok,
     %{
       io_running: row["Slave_IO_Running"],
       sql_running: row["Slave_SQL_Running"],
       using_gtid: row["Using_Gtid"],
       gtid_io_pos: row["Gtid_IO_Pos"],
       last_io_error: row["Last_IO_Error"],
       last_sql_error: row["Last_SQL_Error"],
       seconds_behind: lag(row["Seconds_Behind_Master"])
     }}
  end

  @doc """
  B-45: refuse the async replication tools on a member of a MySQL group.

  A group member (any MEMBER_STATE for itself, OFFLINE included: it rejoins on
  its next start) is managed by Group Replication. Promoting it would lift
  `super_read_only` and fork its GTID history; pointing it at an async source
  or seeding it would overwrite what the group replicates. Use
  `opscenter-mysql-group` there (runbook sql-redis-failover).
  """
  @spec group_guard([map()]) :: :ok | {:error, {:group_replication_member, String.t()}}
  def group_guard([]), do: :ok

  def group_guard([%{"MEMBER_STATE" => state} | _]), do: {:error, {:group_replication_member, state}}

  defp not_in_group(cfg) do
    if mysql?(cfg) do
      case query(
             cfg,
             "SELECT MEMBER_STATE FROM performance_schema.replication_group_members " <>
               "WHERE MEMBER_ID = @@server_uuid"
           ) do
        {:ok, rows} -> group_guard(rows)
        {:error, reason} -> {:error, {:group_check_failed, reason}}
      end
    else
      :ok
    end
  end

  @doc """
  Point a seeded replica at the primary and start streaming.

  Sets `gtid_slave_pos` to `gtid_pos` (refusing to clobber a different
  preset position), CHANGE MASTER … MASTER_USE_GTID=slave_pos, START
  SLAVE, then polls SHOW SLAVE STATUS until both threads run (≤10s).
  The replica must already hold the dump taken at `gtid_pos` (see
  `seed_replica/3`); this function does not seed data.
  """
  @spec configure_replica(String.t(), String.t(), String.t(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def configure_replica(replica, primary, repl_user, repl_password, gtid_pos) do
    with {:ok, rcfg} <- host_config(replica),
         :ok <- not_in_group(rcfg) do
      if mysql?(rcfg),
        do: configure_mysql_replica(replica, rcfg, primary, repl_user, repl_password),
        else: configure_mariadb_replica(replica, rcfg, primary, repl_user, repl_password, gtid_pos)
    end
  end

  # MySQL 8.4: GTID auto-positioning; the replica asks the source for every
  # transaction it lacks, so no position is passed (a seeded replica got
  # gtid_purged from its dump). GET_SOURCE_PUBLIC_KEY lets the
  # caching_sha2_password replication user log in without TLS.
  defp configure_mysql_replica(replica, rcfg, primary, repl_user, repl_password) do
    with {:ok, pcfg} <- host_config(primary),
         :ok <- validate_identifier(repl_user),
         :ok <- validate_password(repl_password),
         :ok <- validate_repl_host(pcfg["host"]),
         _ = run(rcfg, "STOP REPLICA"),
         :ok <-
           run(
             rcfg,
             "CHANGE REPLICATION SOURCE TO SOURCE_HOST='#{pcfg["host"]}', " <>
               "SOURCE_PORT=#{pcfg["port"] || 3306}, " <>
               "SOURCE_USER='#{repl_user}', SOURCE_PASSWORD='#{repl_password}', " <>
               "SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1"
           ),
         :ok <- run(rcfg, "START REPLICA"),
         # A replica never takes direct writes (errant GTIDs). roles/mariadb
         # persists the same on replica hosts; set here too so a replica is
         # protected from the moment it replicates. Survives restarts.
         :ok <- run(rcfg, "SET PERSIST super_read_only = ON") do
      await_replication_running(replica)
    end
  end

  defp configure_mariadb_replica(replica, rcfg, primary, repl_user, repl_password, gtid_pos) do
    with {:ok, pcfg} <- host_config(primary),
         :ok <- validate_identifier(repl_user),
         :ok <- validate_password(repl_password),
         :ok <- validate_gtid_pos(gtid_pos),
         :ok <- validate_repl_host(pcfg["host"]),
         _ = ignore_stop_slave(rcfg),
         :ok <- set_slave_pos(rcfg, gtid_pos),
         :ok <-
           run(
             rcfg,
             "CHANGE MASTER TO MASTER_HOST='#{pcfg["host"]}', " <>
               "MASTER_PORT=#{pcfg["port"] || 3306}, " <>
               "MASTER_USER='#{repl_user}', MASTER_PASSWORD='#{repl_password}', " <>
               "MASTER_USE_GTID=slave_pos"
           ),
         :ok <- run(rcfg, "START SLAVE") do
      await_replication_running(replica)
    end
  end

  @doc """
  Promote a replica to primary: STOP SLAVE + RESET SLAVE ALL. Fence the
  old primary first (stop it / network-isolate it) — accepting writes on
  both sides forks GTID history and the old primary then needs errant-
  GTID reconciliation before it can rejoin as a replica.
  """
  @spec promote_replica(String.t()) :: :ok | {:error, term()}
  def promote_replica(server) do
    with {:ok, cfg} <- host_config(server),
         :ok <- not_in_group(cfg) do
      if mysql?(cfg) do
        # Read-only is persisted (mysqld-auto.cnf) so it survives restarts;
        # lift it the same way, or the promoted primary turns read-only on
        # its next restart. super_read_only first: read_only=OFF alone is
        # refused while it is on.
        with :ok <- run(cfg, "STOP REPLICA"),
             :ok <- run(cfg, "RESET REPLICA ALL"),
             :ok <- run(cfg, "SET PERSIST super_read_only = OFF") do
          run(cfg, "SET PERSIST read_only = OFF")
        end
      else
        with :ok <- run(cfg, "STOP SLAVE"), do: run(cfg, "RESET SLAVE ALL")
      end
    end
  end

  @doc """
  Seed an unconfigured replica from the primary: consistent dump under
  FLUSH TABLES WITH READ LOCK (position captured on the locking
  connection), RESET MASTER + `sql_log_bin=0` load on the replica.
  Returns the captured GTID position for `configure_replica/5`.

  Requires `mariadb-dump`/`mysqldump` and `mariadb`/`mysql` client
  binaries on the control-plane host (the ops_center guest must ship
  the MariaDB client package); `{:error, :dump_tool_missing}` when
  absent. Intended for first-boot bring-up before projects onboard —
  the dump is held in memory, and the read lock blocks primary writes
  for the dump's duration. The dump is `--all-databases` (including
  `mysql` users, so pre-seed databases keep their grants), which
  assumes the fleet-shared root password from the vault on both hosts.
  """
  @spec seed_replica(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def seed_replica(replica, primary, opts \\ []) do
    with {:ok, pcfg} <- host_config(primary),
         {:ok, rcfg} <- host_config(replica),
         :ok <- not_in_group(rcfg) do
      if mysql?(pcfg),
        do: seed_mysql_replica(replica, pcfg),
        else: seed_mariadb_replica(replica, primary, opts)
    end
  end

  # B-5086: MySQL replicas use GTID auto-positioning: the replica asks the
  # primary for every transaction it lacks, so "seeding" copies nothing as
  # long as (a) the primary still holds its whole binlog history (no GTIDs
  # purged) and (b) the replica has no transactions of its own (which would
  # be errant GTIDs after a failover). A freshly initialised server has a
  # few (the image's entrypoint creates root@'%' with the binlog on): a
  # replica without user databases is reset, one with user databases is
  # refused. A dump-based seed (mysqldump --set-gtid-purged) is not built yet.
  defp seed_mysql_replica(replica, pcfg) do
    with {:ok, rcfg} <- host_config(replica),
         {:ok, ""} <-
           global_gtid_set(pcfg, "gtid_purged", :mysql_seed_requires_full_binlog_history),
         {:ok, nil} <- replica |> replication_status() |> wrap_status(),
         :ok <- reset_fresh_replica(rcfg) do
      {:ok, nil}
    end
  end

  defp reset_fresh_replica(rcfg) do
    case query(
           rcfg,
           "SELECT COUNT(*) AS n FROM information_schema.SCHEMATA WHERE SCHEMA_NAME NOT IN (#{@system_schemas})"
         ) do
      {:ok, [%{"n" => 0} | _]} -> run(rcfg, "RESET BINARY LOGS AND GTIDS")
      {:ok, _} -> {:error, :mysql_replica_not_empty}
      {:error, _} = error -> error
    end
  end

  defp global_gtid_set(cfg, var, refusal) when var in ["gtid_purged"] do
    case query(cfg, "SELECT @@GLOBAL.#{var} AS s") do
      {:ok, [%{"s" => set} | _]} ->
        case String.trim(to_string(set)) do
          "" -> {:ok, ""}
          _ -> {:error, refusal}
        end

      {:error, _} = error ->
        error
    end
  end

  defp seed_mariadb_replica(replica, primary, opts) do
    dump_bin = Keyword.get(opts, :dump_bin) || find_tool(["mariadb-dump", "mysqldump"])
    client_bin = Keyword.get(opts, :client_bin) || find_tool(["mariadb", "mysql"])

    with {:ok, pcfg} <- host_config(primary),
         {:ok, rcfg} <- host_config(replica),
         {:ok, dump_bin} <- require_tool(dump_bin),
         {:ok, client_bin} <- require_tool(client_bin),
         {:ok, nil} <- replica |> replication_status() |> wrap_status(),
         {:ok, pos, dump_sql} <- dump_all(pcfg, dump_bin),
         :ok <- run(rcfg, "RESET MASTER"),
         :ok <- load_dump(rcfg, client_bin, dump_sql) do
      {:ok, pos}
    end
  end

  # A configured replica must never be re-seeded destructively.
  defp wrap_status({:ok, nil}), do: {:ok, nil}
  defp wrap_status({:ok, _status}), do: {:error, :replica_already_configured}
  defp wrap_status({:error, _} = error), do: error

  defp dump_all(pcfg, dump_bin) do
    with_read_lock(pcfg, fn conn ->
      with {:ok, %{rows: [[pos]]}} <- MyXQL.query(conn, "SELECT @@gtid_current_pos"),
           :ok <- validate_gtid_pos(pos),
           {:ok, dump} <- run_dump(pcfg, dump_bin) do
        {:ok, pos, dump}
      end
    end)
  end

  # sobelow_skip ["CI.System"]
  #
  # `dump_bin` is resolved by require_tool/1 from a fixed default or an
  # operator option, never from request input; arguments go as a list.
  defp run_dump(pcfg, dump_bin) do
    args =
      [
        "--host=#{pcfg["host"] || "127.0.0.1"}",
        "--port=#{pcfg["port"] || 3306}",
        "--user=#{pcfg["user"] || "root"}",
        "--all-databases",
        "--routines",
        "--events"
      ]

    case System.cmd(dump_bin, args, env: [{"MYSQL_PWD", pcfg["password"] || ""}]) do
      {output, 0} -> {:ok, output}
      {output, status} -> {:error, {:dump_failed, status, String.slice(output, 0, 300)}}
    end
  rescue
    error -> {:error, {:dump_failed, Exception.message(error)}}
  end

  # sobelow_skip ["CI.System", "Traversal.FileModule"]
  #
  # `client_bin` as above; the temp path is built from System.tmp_dir!/0 and
  # a unique integer, never from input.
  defp load_dump(rcfg, client_bin, dump_sql) do
    # System.cmd/3 has no stdin input option: stage the dump in a temp
    # file and let the client SOURCE it (same headless session that
    # sets sql_log_bin=0 first).
    path =
      Path.join(
        System.tmp_dir!(),
        "opscenter_seed_#{:erlang.unique_integer([:positive])}.sql"
      )

    try do
      File.write!(path, "SET sql_log_bin=0;\n" <> dump_sql)

      args = [
        "--host=#{rcfg["host"] || "127.0.0.1"}",
        "--port=#{rcfg["port"] || 3306}",
        "--user=#{rcfg["user"] || "root"}",
        "-e",
        "SOURCE #{path}"
      ]

      case System.cmd(client_bin, args, env: [{"MYSQL_PWD", rcfg["password"] || ""}]) do
        {_output, 0} -> :ok
        {output, status} -> {:error, {:load_failed, status, String.slice(output, 0, 300)}}
      end
    rescue
      error -> {:error, {:load_failed, Exception.message(error)}}
    after
      File.rm(path)
    end
  end

  # Hold FLUSH TABLES WITH READ LOCK on ONE connection while fun runs
  # (the per-query connections elsewhere cannot hold it across calls).
  defp with_read_lock(cfg, fun) do
    case MyXQL.start_link(conn_opts(cfg)) do
      {:ok, conn} ->
        try do
          case MyXQL.query(conn, "FLUSH TABLES WITH READ LOCK") do
            {:ok, _} -> fun.(conn)
            {:error, %MyXQL.Error{} = error} -> {:error, {:mariadb, Exception.message(error)}}
          end
        after
          try do
            MyXQL.query(conn, "UNLOCK TABLES")
          catch
            _, _ -> :ok
          end

          try do
            GenServer.stop(conn)
          catch
            :exit, _ -> :ok
          end
        end

      {:error, reason} ->
        {:error, {:mariadb_connect, inspect(reason)}}
    end
  end

  defp set_slave_pos(cfg, gtid_pos) do
    with {:ok, current} <- gtid_slave_pos(cfg) do
      cond do
        current == gtid_pos -> :ok
        current in [nil, ""] -> run(cfg, "SET GLOBAL gtid_slave_pos='#{gtid_pos}'")
        true -> {:error, :gtid_slave_pos_mismatch}
      end
    end
  end

  defp gtid_slave_pos(cfg) do
    case query(cfg, "SELECT @@gtid_slave_pos AS pos") do
      {:ok, rows} -> {:ok, rows |> List.first() |> get_pos("pos")}
      {:error, _} = error -> error
    end
  end

  defp get_pos(nil, _key), do: nil
  defp get_pos(row, key), do: normalize_pos(row[key])

  defp normalize_pos(nil), do: nil
  defp normalize_pos(""), do: nil
  defp normalize_pos(pos), do: pos

  defp ignore_stop_slave(cfg) do
    _ = run(cfg, "STOP SLAVE")
    :ok
  end

  defp await_replication_running(server, attempts_left \\ 10)
  defp await_replication_running(_server, 0), do: {:error, :replication_not_running}

  defp await_replication_running(server, attempts_left) do
    case replication_status(server) do
      {:ok, %{io_running: "Yes", sql_running: "Yes"}} ->
        :ok

      {:ok, %{last_io_error: msg}} when is_binary(msg) and msg != "" ->
        {:error, {:replication_io, String.slice(msg, 0, 300)}}

      {:ok, %{last_sql_error: msg}} when is_binary(msg) and msg != "" ->
        {:error, {:replication_sql, String.slice(msg, 0, 300)}}

      _ ->
        Process.sleep(1_000)
        await_replication_running(server, attempts_left - 1)
    end
  end

  defp validate_gtid_pos(pos) when is_binary(pos) do
    if Regex.match?(@gtid_pos_regex, pos), do: :ok, else: {:error, :invalid_gtid_pos}
  end

  defp validate_gtid_pos(_), do: {:error, :invalid_gtid_pos}

  defp validate_repl_host(host) when is_binary(host) do
    if Regex.match?(@repl_host_regex, host), do: :ok, else: {:error, :invalid_host}
  end

  defp validate_repl_host(_), do: {:error, :invalid_host}

  defp find_tool(names), do: Enum.find_value(names, &System.find_executable/1)

  defp require_tool(nil), do: {:error, :dump_tool_missing}

  defp require_tool(path) do
    case System.find_executable(path) do
      nil -> {:error, :dump_tool_missing}
      found -> {:ok, found}
    end
  end

  # --- plumbing -------------------------------------------------------------

  defp validate_identifier(name) when is_binary(name) do
    if Regex.match?(@identifier_regex, name), do: :ok, else: {:error, :invalid_identifier}
  end

  defp validate_identifier(_), do: {:error, :invalid_identifier}

  defp validate_password(pw) when is_binary(pw) and pw != "" do
    if Regex.match?(@password_regex, pw), do: :ok, else: {:error, :unsafe_password}
  end

  defp validate_password(_), do: {:error, :unsafe_password}

  defp run(cfg, sql, params \\ []) do
    case query(cfg, sql, params) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp conn_opts(cfg) do
    [
      hostname: cfg["host"] || "127.0.0.1",
      port: cfg["port"] || 3306,
      username: cfg["user"] || "root",
      password: cfg["password"] || "",
      database: nil,
      connect_timeout: 5_000,
      timeout: 15_000
    ]
  end

  defp query(cfg, sql, params \\ []) do
    case MyXQL.start_link(conn_opts(cfg)) do
      {:ok, conn} ->
        try do
          case MyXQL.query(conn, sql, params) do
            {:ok, %{rows: rows, columns: columns}} ->
              # DDL statements return columns: nil — normalize to [].
              cols = columns || []
              {:ok, Enum.map(rows || [], fn row -> Map.new(Enum.zip(cols, row)) end)}

            {:error, %MyXQL.Error{} = error} ->
              {:error, {:mariadb, error |> Exception.message() |> String.slice(0, 300)}}
          end
        after
          try do
            GenServer.stop(conn)
          catch
            :exit, _ -> :ok
          end
        end

      {:error, reason} ->
        {:error, {:mariadb_connect, reason |> inspect() |> String.slice(0, 300)}}
    end
  rescue
    error -> {:error, {:mariadb, error |> Exception.message() |> String.slice(0, 300)}}
  end
end
