defmodule OpsCenter.Infrastructure.PostgresRefreshIntegrationTest do
  @moduledoc """
  B-5302: the whole Postgres refresh against a real server: the local test
  cluster stands in for the Patroni leader. A local runner runs each step
  with `psql`, `pg_dump` and `pg_restore` instead of over SSH, so the
  catalogue queries, the restore, the anonymisation, the ownership hand-over
  and the rename swap all meet a real Postgres.

  Needs a superuser connection (the test repo's) and the client tools on
  PATH (excluded by default like the MariaDB one). Run with
  `mix test --include external_containers <this file>`.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Anonymise.Coverage
  alias OpsCenter.Anonymise.Rules
  alias OpsCenter.Anonymise.Sql
  alias OpsCenter.Anonymise.Verify
  alias OpsCenter.Infrastructure.PostgresRefresh, as: PG

  @moduletag :external_containers

  @live "b5302it_live"
  @test "b5302it_test"
  @scratch "b5302it_test__refresh_1"
  @old "b5302it_test__old_1"
  @role "b5302it_app"

  defp conn_env do
    repo = Application.fetch_env!(:ops_center, OpsCenter.Repo)

    [
      {"PGHOST", repo[:hostname] || "localhost"},
      {"PGPORT", to_string(repo[:port] || 5432)},
      {"PGUSER", repo[:username]},
      {"PGPASSWORD", repo[:password] || ""}
    ]
  end

  defp local_runner(dump_dir) do
    fn _host, step ->
      {cmd, args, cleanup} = local_command(step, dump_dir)

      try do
        case System.cmd(cmd, args, env: conn_env(), stderr_to_stdout: true) do
          {out, 0} -> {:ok, out}
          {out, status} -> {:error, {:exit, status, out}}
        end
      after
        cleanup.()
      end
    end
  end

  defp local_command(%{tool: :psql, db: db, sql: sql} = step, dump_dir) do
    file = Path.join(dump_dir, "step_#{System.unique_integer([:positive])}.sql")
    File.write!(file, sql)
    tx = if step[:single_transaction], do: ["--single-transaction"], else: []

    {"psql", ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1"] ++ tx ++ ["-d", db, "-f", file], fn -> File.rm(file) end}
  end

  # the same umask as remote_command/1's pg_dump
  defp local_command(%{tool: :pg_dump, db: db, file: file}, _),
    do:
      {"sh", ["-c", ~s(umask 077 && exec "$0" "$@"), "pg_dump", "-Fc", "--no-owner", "--no-privileges", "-f", file, db],
       fn -> :ok end}

  defp local_command(%{tool: :pg_restore, db: db, file: file}, _),
    do: {"pg_restore", ["--no-owner", "--no-privileges", "--exit-on-error", "-d", db, file], fn -> :ok end}

  defp local_command(%{tool: :rm, file: file}, _), do: {"rm", ["-f", file], fn -> :ok end}

  defp psql!(db, sql, env \\ nil) do
    case System.cmd(
           "psql",
           ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", "-d", db, "-c", sql],
           env: env || conn_env(),
           stderr_to_stdout: true
         ) do
      {out, 0} -> String.trim(out)
      {out, status} -> flunk("psql #{db} exited #{status}: #{out}")
    end
  end

  defp cleanup! do
    for db <- [@scratch, @old, @test, @live],
        do: psql!("postgres", ~s|DROP DATABASE IF EXISTS "#{db}" WITH (FORCE)|)

    psql!("postgres", "DROP ROLE IF EXISTS #{@role}")
  end

  setup do
    dump_dir = Path.join(System.tmp_dir!(), "b5302it_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dump_dir)
    password = 12 |> :crypto.strong_rand_bytes() |> Base.encode16()

    cleanup!()
    psql!("postgres", "CREATE ROLE #{@role} LOGIN PASSWORD '#{password}'")

    for db <- [@live, @test] do
      psql!("postgres", ~s|CREATE DATABASE "#{db}" OWNER #{@role}|)
      psql!(db, "ALTER SCHEMA public OWNER TO #{@role}")
    end

    schema = """
    SET ROLE #{@role};
    CREATE TYPE mood AS ENUM ('calm', 'busy');
    CREATE TABLE users (id serial PRIMARY KEY, email varchar(191) NOT NULL UNIQUE,
      name varchar(40), notes text, diet varchar(64) NOT NULL DEFAULT '', mood mood);
    CREATE TABLE sessions (id text PRIMARY KEY, payload text);
    """

    psql!(@live, schema)
    psql!(@test, schema)

    psql!(@live, """
    INSERT INTO users (email, name, notes, diet, mood) VALUES
      ('anna@real.example', 'Anna Rossi', 'met at the retreat', 'vegan', 'calm'),
      ('ben@real.example', NULL, NULL, 'gluten free', 'busy');
    INSERT INTO sessions VALUES ('s1', 'token');
    """)

    psql!(
      @test,
      "INSERT INTO users (email, name, diet) VALUES ('old@test.example', 'Old Test', '')"
    )

    Application.put_env(:ops_center, PG, runner: local_runner(dump_dir), dump_dir: dump_dir)

    on_exit(fn ->
      Application.delete_env(:ops_center, PG)
      cleanup!()
      File.rm_rf(dump_dir)
    end)

    %{password: password, dump_dir: dump_dir}
  end

  test "live is refreshed into test: anonymised, owned by test's role, test's old data kept aside",
       %{
         password: password,
         dump_dir: dump_dir
       } do
    assert PG.unsupported_objects("h", @live) == {:ok, []}

    path = Path.join(System.tmp_dir!(), "opscenter_refresh_1.sql")
    assert :ok = PG.dump("h", @live, path)
    assert [dump] = Path.wildcard(Path.join(dump_dir, "*.dump"))
    assert Bitwise.band(File.stat!(dump).mode, 0o077) == 0

    assert :ok = PG.create_database("h", @scratch)
    assert :ok = PG.load("h", @scratch, path)
    assert Path.wildcard(Path.join(dump_dir, "*.dump")) == []

    assert {:ok, columns} = PG.columns("h", @scratch)

    assert %{
             table: "users",
             column: "email",
             data_type: "varchar",
             nullable: false,
             max_length: 191
           } in columns

    assert %{table: "users", column: "mood", data_type: "mood"} =
             Enum.find(columns, &(&1.column == "mood"))

    {:ok, rules} =
      Rules.parse("""
      version: 1
      tables:
        users:
          email: fake_email
          name: fake_name
          notes: "null"
          mood: keep
        sessions: truncate_table
      """)

    coverage = Coverage.check(columns, rules)
    assert coverage.ok?
    assert {:ok, plan} = Sql.plan(coverage, :postgres)
    assert :ok = PG.apply("h", @scratch, "k-#{System.unique_integer()}", plan)

    assert {:ok, counts} = PG.counts("h", @scratch, Verify.queries(coverage, :postgres))
    assert :ok = Verify.judge(counts)

    assert :ok = PG.swap("h", @test, @scratch, @old)

    # test now holds live's rows, anonymised; diet (special category) nulled to ''
    rows =
      psql!(
        @test,
        "SELECT email, coalesce(name, '-'), coalesce(notes, '-'), diet, mood FROM users ORDER BY id"
      )

    assert [r1, r2] = String.split(rows, "\n")
    assert r1 =~ ~r/\Auser-[0-9a-f]{16}@example\.invalid\|Name [0-9A-F]{8}\|-\|\|calm\z/
    assert r2 =~ ~r/\Auser-[0-9a-f]{16}@example\.invalid\|-\|-\|\|busy\z/
    assert psql!(@test, "SELECT count(*) FROM sessions") == "0"

    # the old test data is kept aside, closed to connections, until the
    # refresh drops it
    assert psql!("postgres", "SELECT datallowconn FROM pg_database WHERE datname = '#{@old}'") ==
             "f"

    psql!("postgres", ~s|ALTER DATABASE "#{@old}" ALLOW_CONNECTIONS true|)
    assert psql!(@old, "SELECT email FROM users") == "old@test.example"

    # test's role owns the new database and its objects, and can use them
    assert psql!(
             "postgres",
             "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = '#{@test}'"
           ) == @role

    app_env =
      [{"PGUSER", @role}, {"PGPASSWORD", password}] ++
        Enum.reject(conn_env(), &(elem(&1, 0) in ["PGUSER", "PGPASSWORD"]))

    assert psql!(
             @test,
             "INSERT INTO users (email, diet, mood) VALUES ('new@example.invalid', '', 'calm') RETURNING id",
             app_env
           ) == "3"

    assert psql!(@test, "SELECT count(*) FROM users", app_env) == "3"
    assert psql!(@test, "ALTER TABLE users ADD COLUMN migrated boolean", app_env) == ""

    assert :ok = PG.drop("h", @old)
    assert psql!("postgres", "SELECT count(*) FROM pg_database WHERE datname = '#{@old}'") == "0"
  end

  test "views, functions and triggers in live are named" do
    psql!(@live, """
    SET ROLE #{@role};
    CREATE VIEW v_users AS SELECT id FROM users;
    CREATE FUNCTION touch() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
    CREATE TRIGGER users_touch BEFORE UPDATE ON users FOR EACH ROW EXECUTE FUNCTION touch();
    """)

    assert {:ok, objects} = PG.unsupported_objects("h", @live)
    assert Enum.sort(objects) == ["function touch", "trigger users_touch", "view v_users"]
  end

  test "a swap that cannot rename lets connections back into test" do
    assert :ok = PG.create_database("h", @scratch)
    # @old already exists, so the rename fails inside the transaction
    psql!("postgres", ~s|CREATE DATABASE "#{@old}"|)

    assert {:error, {:swap_failed, _}} = PG.swap("h", @test, @scratch, @old)

    assert psql!("postgres", "SELECT datallowconn FROM pg_database WHERE datname = '#{@test}'") ==
             "t"

    assert psql!(@test, "SELECT email FROM users") == "old@test.example"
  end
end
