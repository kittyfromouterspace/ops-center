defmodule OpsCenter.Infrastructure.MariaDBReplicationIntegrationTest do
  @moduledoc """
  Live GTID replication proof for MariaDBAdmin's configure/promote path
  (B-4732 follow-up), against two podman MariaDB containers started with
  the Ansible role's exact flags. Excluded by default
  (`:external_containers`); run explicitly:

      mix test --include external_containers test/ops_center/infrastructure/mariadb_replication_integration_test.exs

  Seeding here is done by hand via `podman exec` (dump under no
  concurrent writes, load with sql_log_bin=0 after RESET MASTER).
  `MariaDBAdmin.seed_replica/3` itself (read-locked dump via client
  binaries on the runner host) is covered by the sibling
  `mariadb_seed_replica_integration_test.exs`, which skips when
  `mariadb-dump`/`mariadb` are not on PATH.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Infrastructure.MariaDBAdmin

  @moduletag :external_containers
  @moduletag timeout: 600_000

  # Elixir 1.20 ExUnit skips only via the :skip tag (setup callbacks
  # returning {:skip, _} are rejected); set it conditionally.
  if !System.find_executable("podman") do
    @moduletag skip: "podman not available"
  end

  # seed_replica/3 itself is covered by the sibling seed test module,
  # which conditionally tags itself :skip when client binaries are absent.

  defp free_port do
    {:ok, listen} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    port
  end

  defp podman_rm(name), do: System.cmd("podman", ["rm", "-f", name], stderr_to_stdout: true)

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

  defp start_mariadb(name, port, server_id) do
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
          "MARIADB_ROOT_PASSWORD=testrootpw",
          "docker.io/library/mariadb:11",
          "--port=#{port}",
          "--bind-address=127.0.0.1",
          "--server-id=#{server_id}",
          "--gtid-strict-mode=on",
          "--log-bin=mysql-bin",
          "--binlog-format=ROW"
        ],
        stderr_to_stdout: true
      )

    on_exit(fn -> podman_rm(name) end)
    :ok
  end

  defp sql(port, statement) do
    {:ok, conn} =
      MyXQL.start_link(
        hostname: "127.0.0.1",
        port: port,
        username: "root",
        password: "testrootpw",
        database: nil
      )

    try do
      {:ok, %{rows: rows}} = MyXQL.query(conn, statement)
      rows
    after
      try do
        GenServer.stop(conn)
      catch
        :exit, _ -> :ok
      end
    end
  end

  defp sql1(port, statement) do
    [[value] | _] = sql(port, statement)
    value
  end

  test "seed -> configure_replica streams GTID writes -> promote_replica writes" do
    suffix = System.unique_integer([:positive])
    pname = "opscenter-test-maria-p-#{suffix}"
    rname = "opscenter-test-maria-r-#{suffix}"
    pport = free_port()
    rport = free_port()

    :ok = start_mariadb(pname, pport, 1)
    :ok = start_mariadb(rname, rport, 2)

    Application.put_env(:ops_center, :mariadb_hosts, %{
      "repl-primary" => %{
        "host" => "127.0.0.1",
        "port" => pport,
        "user" => "root",
        "password" => "testrootpw"
      },
      "repl-replica" => %{
        "host" => "127.0.0.1",
        "port" => rport,
        "user" => "root",
        "password" => "testrootpw"
      }
    })

    on_exit(fn -> Application.delete_env(:ops_center, :mariadb_hosts) end)

    # seed_replica refuses cleanly when client binaries are absent.
    assert {:error, :dump_tool_missing} ==
             MariaDBAdmin.seed_replica("repl-replica", "repl-primary",
               dump_bin: "/nonexistent/mariadb-dump",
               client_bin: "/nonexistent/mariadb"
             )

    assert :ok == wait_until(fn -> MariaDBAdmin.ping("repl-primary") end)
    assert :ok == wait_until(fn -> MariaDBAdmin.ping("repl-replica") end)

    assert :ok == MariaDBAdmin.ensure_replication_user("repl-primary", "repl", "ReplPw123456")

    _ = sql(pport, "CREATE DATABASE repltest")

    _ =
      sql(
        pport,
        "CREATE TABLE repltest.t (id INT PRIMARY KEY AUTO_INCREMENT, v VARCHAR(64))"
      )

    _ = sql(pport, "INSERT INTO repltest.t (v) VALUES ('seeded-row')")

    assert {:ok, pos} = MariaDBAdmin.current_gtid_pos("repl-primary")
    assert is_binary(pos)

    # Manual seed via container exec (no concurrent writes in flight):
    # dump the primary, RESET MASTER + sql_log_bin=0 load on the replica.
    {dump, 0} =
      System.cmd("podman", [
        "exec",
        pname,
        "mariadb-dump",
        "-uroot",
        "-ptestrootpw",
        "--all-databases"
      ])

    {_, 0} =
      System.cmd("podman", [
        "exec",
        rname,
        "mariadb",
        "-uroot",
        "-ptestrootpw",
        "-e",
        "RESET MASTER"
      ])

    seed_path =
      Path.join(
        System.tmp_dir!(),
        "opscenter_repl_seed_#{:erlang.unique_integer([:positive])}.sql"
      )

    File.write!(seed_path, "SET sql_log_bin=0;\n" <> dump)
    on_exit(fn -> File.rm(seed_path) end)

    {_, 0} = System.cmd("podman", ["cp", seed_path, "#{rname}:/tmp/seed.sql"])

    {_, 0} =
      System.cmd("podman", [
        "exec",
        rname,
        "mariadb",
        "-uroot",
        "-ptestrootpw",
        "-e",
        "SOURCE /tmp/seed.sql"
      ])

    assert "seeded-row" == sql1(rport, "SELECT v FROM repltest.t ORDER BY id LIMIT 1")

    assert :ok ==
             MariaDBAdmin.configure_replica(
               "repl-replica",
               "repl-primary",
               "repl",
               "ReplPw123456",
               pos
             )

    assert {:ok, %{io_running: "Yes", sql_running: "Yes"}} =
             MariaDBAdmin.replication_status("repl-replica")

    _ = sql(pport, "INSERT INTO repltest.t (v) VALUES ('streamed-row')")

    assert :ok ==
             wait_until(fn ->
               if sql1(rport, "SELECT COUNT(*) FROM repltest.t WHERE v = 'streamed-row'") == 1,
                 do: :ok,
                 else: :error
             end)

    # Fence the old primary, then promote via the admin API.
    {_, 0} = System.cmd("podman", ["stop", pname])
    assert :ok == MariaDBAdmin.promote_replica("repl-replica")
    assert {:ok, nil} == MariaDBAdmin.replication_status("repl-replica")

    _ = sql(rport, "INSERT INTO repltest.t (v) VALUES ('after-promotion')")

    assert 3 == sql1(rport, "SELECT COUNT(*) FROM repltest.t")
  end
end
