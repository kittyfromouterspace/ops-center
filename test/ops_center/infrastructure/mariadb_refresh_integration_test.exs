defmodule OpsCenter.Infrastructure.MariaDBRefreshIntegrationTest do
  @moduledoc """
  B-5264: a real refresh of test from live through anonymisation against a
  MariaDB container. Excluded by default (`:external_containers`); run with

      mix test --include external_containers test/ops_center/infrastructure/mariadb_refresh_integration_test.exs

  The client tools run inside the container through wrapper scripts put
  first on PATH; the temp directory is mounted at the same path, so the dump
  file the refresh writes is where the tools look for it.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Environments
  alias OpsCenter.Environments.Refresh
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.MariaDBAdmin

  require Ash.Query

  @moduletag :external_containers
  @moduletag timeout: 300_000

  @hash String.duplicate("c", 64)
  @rules """
  version: 1
  tables:
    users:
      email: fake_email
      name: fake_name
      notes: "null"
    sessions: truncate_table
  """

  setup do
    if System.find_executable("podman"), do: start(), else: {:skip, "podman not available"}
  end

  defp start do
    port = free_port()
    name = "opscenter-test-refresh-#{System.unique_integer([:positive])}"
    tmp = Path.join(System.tmp_dir!(), name)
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)

    {_, 0} =
      System.cmd(
        "podman",
        ~w(run -d --rm --name #{name} --network host -v #{tmp}:#{tmp} -e MARIADB_ROOT_PASSWORD=testrootpw
           docker.io/library/mariadb:11 --port=#{port} --bind-address=127.0.0.1),
        stderr_to_stdout: true
      )

    for tool <- ~w(mariadb-dump mariadb) do
      path = Path.join(bin, tool)
      File.write!(path, "#!/bin/sh\nexec podman exec -i -e MYSQL_PWD #{name} #{tool} \"$@\"\n")
      File.chmod!(path, 0o755)
    end

    prev_path = System.get_env("PATH")
    prev_tmp = System.get_env("TMPDIR")
    System.put_env("PATH", bin <> ":" <> prev_path)
    System.put_env("TMPDIR", tmp)

    Application.put_env(:ops_center, :mariadb_hosts, %{
      "testhost" => %{
        "host" => "127.0.0.1",
        "port" => port,
        "user" => "root",
        "password" => "testrootpw"
      }
    })

    on_exit(fn ->
      System.cmd("podman", ["rm", "-f", name], stderr_to_stdout: true)
      System.put_env("PATH", prev_path)
      if prev_tmp, do: System.put_env("TMPDIR", prev_tmp), else: System.delete_env("TMPDIR")
      Application.delete_env(:ops_center, :mariadb_hosts)
      File.rm_rf(tmp)
    end)

    :ok = wait_until(fn -> MariaDBAdmin.ping("testhost") end)
    :ok
  end

  test "test gets live's rows, anonymised; live is untouched; nothing is left behind" do
    sql!(nil, "CREATE DATABASE shop")
    sql!(nil, "CREATE DATABASE shop_test")

    sql!("shop", """
    CREATE TABLE users (id INT PRIMARY KEY, email VARCHAR(191) NOT NULL UNIQUE, name VARCHAR(40),
                        notes TEXT, created_at DATETIME) ENGINE=InnoDB
    """)

    sql!(
      "shop",
      "CREATE TABLE sessions (id VARCHAR(40) PRIMARY KEY, payload LONGTEXT) ENGINE=InnoDB"
    )

    sql!("shop", """
    INSERT INTO users VALUES
      (1, 'anna@real-customer.example', 'Anna Rossi', 'call after 5', NOW()),
      (2, 'ben@real-customer.example', 'Ben Weber', NULL, NOW())
    """)

    sql!("shop", "INSERT INTO sessions VALUES ('s1', 'token-of-anna')")

    sql!(
      "shop_test",
      "CREATE TABLE users (id INT PRIMARY KEY, email VARCHAR(191) NOT NULL) ENGINE=InnoDB"
    )

    sql!("shop_test", "INSERT INTO users VALUES (99, 'old@example.invalid')")

    t =
      Factory.create!(:project, %{
        slug: "shop_test",
        stack: :laravel,
        database_name: "shop_test",
        target_servers: []
      })

    l =
      Factory.create!(:project, %{
        slug: "shop",
        stack: :laravel,
        database_name: "shop",
        target_servers: []
      })

    {:ok, _} = Environments.link(t.slug, l.slug)

    BuildArtifact.create!(
      %{
        project_id: l.id,
        artifact_hash: @hash,
        artifact_kind: :tarball,
        status: :ready,
        anonymise_rules: @rules
      },
      authorize?: false
    )

    ProjectIntent
    |> Ash.Query.filter(project_id == ^l.id)
    |> Ash.read_one!(authorize?: false)
    |> Ash.Changeset.for_update(:update, %{desired_version: @hash}, authorize?: false)
    |> Ash.update!()

    ProjectIntent
    |> Ash.Changeset.for_create(:create, %{project_id: t.id, desired_version: @hash}, authorize?: false)
    |> Ash.create!()

    t = Ash.get!(Project, t.id, authorize?: false)
    l = Ash.get!(Project, l.id, authorize?: false)

    assert {:ok, outcome} = Refresh.execute(t, l, recycle: fn _, _ -> {:ok, "stub"} end)
    assert outcome =~ "refreshed shop_test from shop"

    rows = sql!("shop_test", "SELECT id, email, name, notes FROM users ORDER BY id")
    assert [[1, e1, n1, nil], [2, e2, n2, nil]] = rows
    assert e1 =~ ~r/\Auser-[0-9a-f]{16}@example\.invalid\z/
    assert e2 =~ ~r/\Auser-[0-9a-f]{16}@example\.invalid\z/
    refute e1 == e2
    refute n1 =~ "Anna"
    refute n2 =~ "Ben"
    assert sql!("shop_test", "SELECT COUNT(*) FROM sessions") == [[0]]

    assert sql!("shop", "SELECT email FROM users ORDER BY id") ==
             [["anna@real-customer.example"], ["ben@real-customer.example"]]

    assert sql!("shop", "SELECT COUNT(*) FROM sessions") == [[1]]

    left =
      sql!(
        nil,
        "SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME LIKE 'shop\\_test\\_\\_%'"
      )

    assert left == []
    assert Path.wildcard(Path.join(System.tmp_dir!(), "opscenter_refresh_*.sql")) == []
  end

  defp sql!(db, statement) do
    {:ok, conn} =
      MyXQL.start_link(
        hostname: "127.0.0.1",
        port: Application.get_env(:ops_center, :mariadb_hosts)["testhost"]["port"],
        username: "root",
        password: "testrootpw",
        database: db
      )

    try do
      %{rows: rows} = MyXQL.query!(conn, statement)
      rows
    after
      GenServer.stop(conn)
    end
  end

  defp free_port do
    {:ok, listen} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    port
  end

  defp wait_until(fun, attempts \\ 60) do
    case fun.() do
      :ok ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(1_000)
        wait_until(fun, attempts - 1)

      _ ->
        {:error, :timeout}
    end
  end
end
