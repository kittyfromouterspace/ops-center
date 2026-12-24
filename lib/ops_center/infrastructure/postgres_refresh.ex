defmodule OpsCenter.Infrastructure.PostgresRefresh do
  @moduledoc """
  B-5302: the Postgres primitives of a refresh of test from live
  (`OpsCenter.Environments.RefreshDb`).

  Every step runs as `postgres` on the Patroni leader over SSH, the path
  `SshProvisioner` uses to create Postgres project databases (owner
  decision 2026-12-24). `pg_dump` and `pg_restore` run on the host, so the
  dump never leaves it, and core holds no database superuser credential.
  Live and test share the cluster, so the leader is both the dump source and
  test's home: a Patroni replica is a read-only standby on another host, and
  the load needs the file where it was written.

  A step is a map (`%{tool: :psql | :pg_dump | :pg_restore | :rm, …}`) that
  `remote_command/1` turns into one shell command. SQL reaches `psql`
  base64-encoded and decoded into its stdin, so no SQL is ever shell text.
  Database names are checked against `[A-Za-z0-9_]{1,63}` and quoted; values
  are literals rendered with `standard_conforming_strings = on` (quotes
  doubled, NUL refused). Output that matters comes back as one JSON line.

  The runner (`runner:` in this module's app env, `(host, step) ->
  {:ok, out} | {:error, reason}`) and the leader lookup (`leader:`) are
  injectable for tests.

  The swap renames databases (owner decision): the scratch database and
  every relation and type in its `public` schema go to test's database owner,
  then test stops taking connections, its sessions end, and both renames run
  in one transaction. A failed swap lets connections back into test. The
  old database keeps `ALLOW_CONNECTIONS false` until the refresh drops it:
  no app reaches it by accident (allow connections by hand to recover from
  it).
  """

  @behaviour OpsCenter.Environments.RefreshDb

  alias OpsCenter.Anonymise.Sql
  alias OpsCenter.Infrastructure.FirecrackerManager, as: FC
  alias OpsCenter.Infrastructure.Patroni

  @ident ~r/\A[A-Za-z0-9_]{1,63}\z/
  @dump_name ~r/\Aopscenter_refresh_([0-9]{1,20})\.sql\z/
  @timeout 1_800_000

  @impl true
  def dialect, do: :postgres

  # --- where ------------------------------------------------------------------

  @impl true
  def home_server(_project), do: leader()

  @impl true
  def source_server(_live), do: leader()

  defp leader do
    case config(:leader) do
      nil -> leader_host(Patroni.cluster())
      fun -> fun.()
    end
  end

  @doc "The majority-confirmed leader's host from `Patroni.cluster/0`'s result."
  @spec leader_host({:ok, map()} | {:error, term()}) :: {:ok, String.t()} | {:error, term()}
  def leader_host({:ok, %{leader_view: true, members: members}}) do
    case Enum.find(members, &(&1["leader"] == true)) do
      %{"host" => host} when is_binary(host) and host != "" -> {:ok, host}
      _ -> {:error, :no_confirmed_leader}
    end
  end

  def leader_host({:ok, _}), do: {:error, :no_confirmed_leader}
  def leader_host({:error, _} = err), do: err

  # --- steps ------------------------------------------------------------------

  @impl true
  def unsupported_objects(server, db) do
    sql = """
    SELECT coalesce(json_agg(o), '[]') FROM (
      SELECT CASE c.relkind WHEN 'm' THEN 'materialized view ' ELSE 'view ' END || c.relname AS o
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
       WHERE c.relkind IN ('v', 'm') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
         AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')
      UNION ALL
      SELECT CASE p.prokind WHEN 'p' THEN 'procedure ' ELSE 'function ' END || p.proname
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
       WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg_toast%'
         AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e')
      UNION ALL
      SELECT 'trigger ' || t.tgname
        FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
       WHERE NOT t.tgisinternal AND n.nspname NOT IN ('pg_catalog', 'information_schema')
      UNION ALL
      SELECT 'event trigger ' || evtname FROM pg_event_trigger
      UNION ALL
      SELECT 'table outside public ' || table_schema || '.' || table_name
        FROM information_schema.tables
       WHERE table_type = 'BASE TABLE' AND table_schema NOT IN ('public', 'pg_catalog', 'information_schema')
      UNION ALL
      SELECT 'large objects' WHERE EXISTS (SELECT 1 FROM pg_largeobject_metadata)
    ) x
    """

    with :ok <- ident(db), do: psql_json(server, db, sql)
  end

  @impl true
  def dump(server, db, path) do
    with :ok <- ident(db), {:ok, file} <- host_file(path) do
      case run(server, %{tool: :pg_dump, db: db, file: file}) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, {:dump_failed, reason}}
      end
    end
  end

  @impl true
  def create_database(server, name) do
    with :ok <- ident(name) do
      sql = """
      CREATE DATABASE #{q(name)} OWNER postgres;
      REVOKE CONNECT ON DATABASE #{q(name)} FROM PUBLIC;
      """

      psql_ok(server, "postgres", sql)
    end
  end

  @impl true
  def load(server, db, path) do
    with :ok <- ident(db), {:ok, file} <- host_file(path) do
      result = run(server, %{tool: :pg_restore, db: db, file: file})
      _ = run(server, %{tool: :rm, file: file})

      case result do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, {:load_failed, reason}}
      end
    end
  end

  @impl true
  def columns(server, db) do
    sql = """
    SELECT coalesce(json_agg(json_build_object(
             'table', c.table_name, 'column', c.column_name, 'data_type', c.udt_name,
             'nullable', c.is_nullable = 'YES', 'max_length', c.character_maximum_length)
             ORDER BY c.table_name, c.ordinal_position), '[]')
      FROM information_schema.columns c
      JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
     WHERE c.table_schema = 'public' AND t.table_type = 'BASE TABLE'
    """

    with :ok <- ident(db), {:ok, rows} <- psql_json(server, db, sql) do
      {:ok,
       Enum.map(rows, fn r ->
         %{
           table: r["table"],
           column: r["column"],
           data_type: r["data_type"],
           nullable: r["nullable"],
           max_length: r["max_length"]
         }
       end)}
    end
  end

  @impl true
  def apply(server, db, key, %{truncates: truncates, updates: updates}) do
    with :ok <- ident(db),
         {:ok, set_key} <- render("SET anon.key = $1", [key]),
         {:ok, rendered} <- render_all(updates) do
      # SET prints nothing, so the key never comes back in psql's output.
      # (A SELECT set_config(...) under WHERE false is folded away by the
      # planner and never sets it.)
      sql =
        Enum.join(
          ["SET standard_conforming_strings = on", set_key] ++ truncates ++ rendered,
          ";\n"
        ) <> ";\n"

      psql_ok(server, db, sql, single_transaction: true)
    end
  end

  @impl true
  def counts(_server, _db, []), do: {:ok, []}

  def counts(server, db, queries) do
    sql = "SELECT json_build_array(" <> Enum.map_join(queries, ", ", &"(#{&1.sql})") <> ")"

    with :ok <- ident(db), {:ok, ns} <- psql_json(server, db, sql) do
      {:ok, queries |> Enum.zip(ns) |> Enum.map(fn {q, n} -> %{label: q.label, n: n} end)}
    end
  end

  @impl true
  def swap(server, target, scratch, old) do
    with :ok <- ident(target),
         :ok <- ident(scratch),
         :ok <- ident(old),
         {:ok, %{owner: owner, default_acl: default_acl}} <- owner_of(server, target),
         :ok <- psql_ok(server, scratch, chown_sql(scratch, owner), single_transaction: true) do
      case run(server, psql(server_db(), rename_sql(target, scratch, old, default_acl))) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          _ =
            run(
              server,
              psql(server_db(), "ALTER DATABASE #{q(target)} ALLOW_CONNECTIONS true;\n")
            )

          {:error, {:swap_failed, reason}}
      end
    end
  end

  @impl true
  def drop(server, name) do
    with :ok <- ident(name) do
      psql_ok(server, "postgres", "DROP DATABASE IF EXISTS #{q(name)} WITH (FORCE);\n")
    end
  end

  # --- swap SQL ---------------------------------------------------------------

  defp owner_of(server, target) do
    sql = """
    SELECT json_build_object('owner', pg_get_userbyid(datdba), 'default_acl', datacl IS NULL)
      FROM pg_database WHERE datname = #{literal!(target)}
    """

    case psql_json(server, "postgres", sql) do
      {:ok, %{"owner" => owner, "default_acl" => acl}} ->
        with :ok <- ident(owner), do: {:ok, %{owner: owner, default_acl: acl == true}}

      {:ok, nil} ->
        {:error, {:no_database, target}}

      {:error, _} = err ->
        err
    end
  end

  # Ownership of the schema, every relation (sequences owned by a column move
  # with their table) and every standalone type, then the database.
  defp chown_sql(scratch, owner) do
    o = literal!(owner)

    """
    ALTER SCHEMA public OWNER TO #{q(owner)};
    DO $chown$
    DECLARE r record;
    BEGIN
      FOR r IN
        SELECT format('ALTER %s %I.%I OWNER TO %I',
                 CASE c.relkind WHEN 'S' THEN 'SEQUENCE' WHEN 'v' THEN 'VIEW'
                   WHEN 'm' THEN 'MATERIALIZED VIEW' WHEN 'f' THEN 'FOREIGN TABLE'
                   WHEN 'c' THEN 'TYPE' ELSE 'TABLE' END,
                 n.nspname, c.relname, #{o}) AS stmt
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
         WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'S', 'v', 'm', 'f', 'c')
           AND NOT (c.relkind = 'S' AND EXISTS (
             SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid
               AND d.refclassid = 'pg_class'::regclass AND d.deptype IN ('a', 'i')))
      LOOP EXECUTE r.stmt; END LOOP;
      FOR r IN
        SELECT format('ALTER TYPE %I.%I OWNER TO %I', n.nspname, t.typname, #{o}) AS stmt
          FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
         WHERE n.nspname = 'public' AND t.typtype IN ('e', 'd', 'r')
           AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_type'::regclass AND d.objid = t.oid AND d.deptype = 'e')
      LOOP EXECUTE r.stmt; END LOOP;
    END
    $chown$;
    ALTER DATABASE #{q(scratch)} OWNER TO #{q(owner)};
    """
  end

  defp rename_sql(target, scratch, old, default_acl) do
    t = q(target)

    """
    ALTER DATABASE #{t} ALLOW_CONNECTIONS false;
    SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity
     WHERE datname IN (#{literal!(target)}, #{literal!(scratch)}) AND pid <> pg_backend_pid();
    DO $wait$
    BEGIN
      FOR i IN 1..50 LOOP
        EXIT WHEN NOT EXISTS (SELECT 1 FROM pg_stat_activity
                               WHERE datname IN (#{literal!(target)}, #{literal!(scratch)}) AND pid <> pg_backend_pid());
        PERFORM pg_sleep(0.2);
      END LOOP;
    END
    $wait$;
    BEGIN;
    ALTER DATABASE #{t} RENAME TO #{q(old)};
    ALTER DATABASE #{q(scratch)} RENAME TO #{t};
    COMMIT;
    ALTER DATABASE #{t} ALLOW_CONNECTIONS true;
    """ <> if(default_acl, do: "GRANT CONNECT ON DATABASE #{t} TO PUBLIC;\n", else: "")
  end

  # --- rendering --------------------------------------------------------------

  defp render_all(updates) do
    Enum.reduce_while(updates, {:ok, []}, fn {sql, params}, {:ok, acc} ->
      case render(sql, params) do
        {:ok, s} -> {:cont, {:ok, acc ++ [s]}}
        err -> {:halt, err}
      end
    end)
  end

  # $n placeholders become literals.
  defp render(sql, params) do
    if Enum.any?(params, &(is_binary(&1) and String.contains?(&1, <<0>>))) do
      {:error, :nul_in_value}
    else
      # Placeholders are replaced in one pass over the original text, so a
      # value that itself contains "$1" is never rewritten.
      rendered =
        Regex.replace(~r/\$(\d+)/, sql, fn whole, n ->
          case Enum.at(params, String.to_integer(n) - 1) do
            nil -> whole
            v -> literal!(v)
          end
        end)

      {:ok, rendered}
    end
  end

  defp literal!(v) when is_binary(v), do: "'" <> String.replace(v, "'", "''") <> "'"
  defp literal!(v) when is_integer(v), do: Integer.to_string(v)

  defp q(name), do: Sql.q(name, :postgres)

  # --- running ----------------------------------------------------------------

  defp server_db, do: "postgres"

  defp psql(db, sql, opts \\ []),
    do: %{tool: :psql, db: db, sql: sql, single_transaction: Keyword.get(opts, :single_transaction, false)}

  defp psql_ok(server, db, sql, opts \\ []) do
    case run(server, psql(db, sql, opts)) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp psql_json(server, db, sql) do
    with {:ok, out} <- run(server, psql(db, sql)) do
      case String.trim(out) do
        "" -> {:ok, nil}
        line -> Jason.decode(line)
      end
    end
  end

  defp run(server, step) do
    runner = config(:runner) || (&ssh/2)
    runner.(server, step)
  end

  @doc """
  The shell command for one step. Only validated names, the fixed dump
  directory and base64 text reach it.
  """
  @spec remote_command(map()) :: String.t()
  def remote_command(%{tool: :psql, db: db, sql: sql} = step) do
    tx = if step[:single_transaction], do: " --single-transaction", else: ""

    "echo #{Base.encode64(sql)} | base64 -d | sudo -u postgres psql -X -q -A -t -v ON_ERROR_STOP=1#{tx} -d #{db}"
  end

  def remote_command(%{tool: :pg_dump, db: db, file: file}),
    do: "sudo -u postgres sh -c 'umask 077 && pg_dump -Fc --no-owner --no-privileges -f #{file} #{db}'"

  def remote_command(%{tool: :pg_restore, db: db, file: file}),
    do: "sudo -u postgres pg_restore --no-owner --no-privileges --exit-on-error -d #{db} #{file}"

  def remote_command(%{tool: :rm, file: file}), do: "sudo -u postgres rm -f #{file}"

  # sobelow_skip ["CI.System"]
  #
  # ssh is found by name; the remote command comes from remote_command/1
  # (validated names, a fixed directory, base64 SQL).
  defp ssh(host, step) do
    case System.find_executable("ssh") do
      nil ->
        {:error, :ssh_not_found}

      ssh ->
        args = [
          "-i",
          FC.host_ssh_key(),
          "-o",
          "ConnectTimeout=30",
          "-o",
          "BatchMode=yes",
          "-o",
          "StrictHostKeyChecking=no",
          "-o",
          "UserKnownHostsFile=/dev/null",
          "#{FC.host_ssh_user()}@#{host}",
          remote_command(step)
        ]

        task = Task.async(fn -> System.cmd(ssh, args, stderr_to_stdout: true) end)

        case Task.yield(task, @timeout) || Task.shutdown(task, :brutal_kill) do
          {:ok, {out, 0}} -> {:ok, out}
          {:ok, {out, status}} -> {:error, {:exit, status, tail(out)}}
          nil -> {:error, :timeout}
        end
    end
  end

  defp tail(out), do: out |> String.split("\n", trim: true) |> Enum.take(-5) |> Enum.join("\n")

  # --- checks -----------------------------------------------------------------

  defp ident(name) when is_binary(name) do
    if Regex.match?(@ident, name), do: :ok, else: {:error, {:bad_identifier, name}}
  end

  defp ident(name), do: {:error, {:bad_identifier, name}}

  # The refresh names its local dump path System.tmp_dir!/opscenter_refresh_<n>.sql;
  # on the host the dump lives under the postgres home with the same number.
  defp host_file(path) when is_binary(path) do
    case Regex.run(@dump_name, Path.basename(path)) do
      [_, n] -> {:ok, Path.join(dump_dir(), "opscenter_refresh_#{n}.dump")}
      _ -> {:error, {:bad_dump_path, path}}
    end
  end

  defp host_file(path), do: {:error, {:bad_dump_path, path}}

  defp dump_dir, do: config(:dump_dir) || "/var/lib/postgresql"

  defp config(key), do: :ops_center |> Application.get_env(__MODULE__, []) |> Keyword.get(key)
end
