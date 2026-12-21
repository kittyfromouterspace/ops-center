defmodule OpsCenter.Infrastructure.MySQLReplicationIntegrationTest do
  @moduledoc """
  B-5086: MariaDBAdmin against MySQL 8.4 hosts (`"engine" => "mysql"`),
  two podman containers started with the role's MySQL flags. Excluded by
  default; run with

      mix test --include external_containers test/ops_center/infrastructure/mysql_replication_integration_test.exs
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Infrastructure.MariaDBAdmin

  @moduletag :external_containers
  @moduletag timeout: 600_000

  if !System.find_executable("podman") do
    @moduletag skip: "podman not available"
  end

  @image "docker.io/library/mysql:8.4"
  @root_pw "TestRootPw123"

  defp free_port do
    {:ok, listen} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    port
  end

  defp wait_until(fun, attempts \\ 120) do
    case fun.() do
      :ok ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(1_000)
        wait_until(fun, attempts - 1)

      other ->
        {:error, other}
    end
  end

  # The role's MySQL flags (roles/mariadb, mariadb_engine: mysql).
  defp start_mysql(name, port, server_id, extra \\ []) do
    {_, 0} =
      System.cmd(
        "podman",
        [
          "run",
          "-d",
          "--rm",
          "--name",
          name,
          "--network",
          "host",
          "-e",
          "MYSQL_ROOT_PASSWORD=#{@root_pw}",
          "-e",
          "MYSQL_ROOT_HOST=%",
          @image,
          "--port=#{port}",
          "--bind-address=127.0.0.1",
          "--mysqlx=OFF",
          "--server-id=#{server_id}",
          "--gtid-mode=ON",
          "--enforce-gtid-consistency=ON",
          "--log-bin=mysql-bin",
          "--host-cache-size=0",
          "--skip-name-resolve"
        ] ++ extra,
        stderr_to_stdout: true
      )

    on_exit(fn -> System.cmd("podman", ["rm", "-f", name], stderr_to_stdout: true) end)
  end

  defp host(port),
    do: %{"host" => "127.0.0.1", "port" => port, "user" => "root", "password" => @root_pw, "engine" => "mysql"}

  defp sql(port, statement) do
    {:ok, conn} =
      MyXQL.start_link(hostname: "127.0.0.1", port: port, username: "root", password: @root_pw)

    try do
      %{rows: rows} = MyXQL.query!(conn, statement, [], query_type: :text)
      rows
    after
      GenServer.stop(conn)
    end
  end

  test "fresh pair: auto-position replication, provisioned DB reaches the replica, promote" do
    suffix = System.unique_integer([:positive])
    {pname, rname} = {"opscenter-test-mysql-p-#{suffix}", "opscenter-test-mysql-r-#{suffix}"}
    {pport, rport} = {free_port(), free_port()}

    start_mysql(pname, pport, 1)
    start_mysql(rname, rport, 2)

    Application.put_env(:ops_center, :mariadb_hosts, %{"p" => host(pport), "r" => host(rport)})
    on_exit(fn -> Application.delete_env(:ops_center, :mariadb_hosts) end)

    assert :ok == wait_until(fn -> MariaDBAdmin.ping("p") end)
    assert :ok == wait_until(fn -> MariaDBAdmin.ping("r") end)

    # What roles/mariadb does on a MySQL replica once the server is up (a
    # server flag would break the image's first-boot initialisation).
    _ = sql(rport, "SET PERSIST super_read_only = ON")

    assert :ok == MariaDBAdmin.ensure_replication_user("p", "repl", "ReplPw123456")

    # Data written before the replica exists (e.g. an imported database):
    # while the primary keeps its whole binlog history, auto-position streams
    # it, so seeding copies nothing.
    _ = sql(pport, "CREATE DATABASE early")
    _ = sql(pport, "CREATE TABLE early.t (id INT PRIMARY KEY) COLLATE utf8mb4_0900_ai_ci")
    _ = sql(pport, "INSERT INTO early.t VALUES (7)")

    assert {:ok, pos} = MariaDBAdmin.seed_replica("r", "p")
    assert {:ok, nil} = MariaDBAdmin.replication_status("r")

    assert :ok == MariaDBAdmin.configure_replica("r", "p", "repl", "ReplPw123456", pos)

    assert :ok ==
             wait_until(
               fn ->
                 try do
                   if sql(rport, "SELECT id FROM early.t") == [[7]], do: :ok, else: :no
                 rescue
                   _ -> :no
                 end
               end,
               30
             )

    assert {:ok, %{io_running: "Yes", sql_running: "Yes", using_gtid: "Yes"}} =
             MariaDBAdmin.replication_status("r")

    # Provisioning on the primary (DB + users) replicates.
    assert :ok ==
             MariaDBAdmin.create_database("p", "appdb", "appuser", "AppPw123456", "RoPw123456")

    _ =
      sql(
        pport,
        "CREATE TABLE appdb.t (id INT PRIMARY KEY, v VARCHAR(32)) COLLATE utf8mb4_0900_ai_ci"
      )

    _ = sql(pport, "INSERT INTO appdb.t VALUES (1, 'hello')")

    assert :ok ==
             wait_until(
               fn ->
                 try do
                   if sql(rport, "SELECT v FROM appdb.t WHERE id = 1") == [["hello"]],
                     do: :ok,
                     else: :no
                 rescue
                   _ -> :no
                 end
               end,
               30
             )

    assert {:ok, gtid} = MariaDBAdmin.current_gtid_pos("p")
    assert is_binary(gtid) and gtid != ""

    # A replica that already configured replication is refused.
    assert {:error, :replica_already_configured} = MariaDBAdmin.seed_replica("r", "p")

    # A target with transactions of its own would carry errant GTIDs: refused.
    # (Here: seeding p from r, p has its own history.)
    assert {:error, :mysql_replica_not_empty} = MariaDBAdmin.seed_replica("p", "r")

    # Once the primary has purged binlogs, auto-position cannot rebuild a new
    # replica from history: refused (a dump-based seed is the follow-up).
    _ = sql(pport, "FLUSH BINARY LOGS")
    _ = sql(pport, "PURGE BINARY LOGS BEFORE NOW() + INTERVAL 1 SECOND")

    assert {:error, :mysql_seed_requires_full_binlog_history} =
             MariaDBAdmin.seed_replica("p", "p")

    # Only the primary takes writes; the replica reports its lag.
    assert ["p"] == MariaDBAdmin.writable_hosts()
    assert :mysql == MariaDBAdmin.engine("r")
    assert {:ok, %{seconds_behind: lag}} = MariaDBAdmin.replication_status("r")
    assert is_integer(lag) and lag >= 0

    # Read-only survives a restart (persisted in the data dir).
    {_, 0} = System.cmd("podman", ["restart", rname], stderr_to_stdout: true)
    assert :ok == wait_until(fn -> MariaDBAdmin.ping("r") end)
    assert [[1]] == sql(rport, "SELECT @@super_read_only")

    assert :ok ==
             wait_until(
               fn ->
                 case MariaDBAdmin.replication_status("r") do
                   {:ok, %{io_running: "Yes", sql_running: "Yes"}} -> :ok
                   other -> other
                 end
               end,
               30
             )

    # The read-only replica refuses a direct write, even from root.
    assert_raise MyXQL.Error, ~r/super-read-only/, fn ->
      sql(rport, "INSERT INTO appdb.t VALUES (3, 'direct')")
    end

    assert :ok == MariaDBAdmin.promote_replica("r")
    # Promotion lifts read-only for good (persisted, not only at runtime).
    assert [[0, 0]] == sql(rport, "SELECT @@super_read_only, @@read_only")
    assert ["p", "r"] == MariaDBAdmin.writable_hosts()
    assert {:ok, nil} = MariaDBAdmin.replication_status("r")
    _ = sql(rport, "INSERT INTO appdb.t VALUES (2, 'after-promote')")
  end
end
