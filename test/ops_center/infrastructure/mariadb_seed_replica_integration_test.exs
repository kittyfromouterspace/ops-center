defmodule OpsCenter.Infrastructure.MariaDBSeedReplicaIntegrationTest do
  @moduledoc """
  End-to-end proof of `MariaDBAdmin.seed_replica/3` (B-4732 follow-up):
  read-locked dump via client binaries on the runner host, RESET MASTER +
  sql_log_bin=0 load on a fresh replica, then configure + stream.

  Excluded by default (`:external_containers`) and skipped entirely
  when `mariadb-dump`/`mariadb` are not on PATH (setup_all). On a dev
  host without the MariaDB client package, extract them from the
  mariadb image instead: `podman cp` the binaries plus
  libedit/libncurses/libtinfo into a temp dir, then run with that dir
  on PATH and LD_LIBRARY_PATH pointing at the libs:

      PATH=/tmp/maria-client/bin:$PATH LD_LIBRARY_PATH=/tmp/maria-client/lib \\
        mix test --include external_containers \\
        test/ops_center/infrastructure/mariadb_seed_replica_integration_test.exs
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Infrastructure.MariaDBAdmin

  @moduletag :external_containers
  @moduletag timeout: 600_000

  # Elixir 1.20 ExUnit skips only via the :skip tag (evaluated from
  # compile-time tags); set it conditionally on runner capabilities.
  if !System.find_executable("podman") do
    @moduletag skip: "podman not available"
  end

  if !(System.find_executable("mariadb-dump") && System.find_executable("mariadb")) do
    @moduletag skip: "mariadb client binaries not on PATH (see moduledoc extraction recipe)"
  end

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

  test "seed_replica/3 seeds a fresh replica end-to-end via client binaries" do
    suffix = System.unique_integer([:positive])
    pname = "opscenter-test-maria-s1-#{suffix}"
    rname = "opscenter-test-maria-s2-#{suffix}"
    pport = free_port()
    rport = free_port()

    :ok = start_mariadb(pname, pport, 1)
    :ok = start_mariadb(rname, rport, 2)

    Application.put_env(:ops_center, :mariadb_hosts, %{
      "seed-primary" => %{
        "host" => "127.0.0.1",
        "port" => pport,
        "user" => "root",
        "password" => "testrootpw"
      },
      "seed-replica" => %{
        "host" => "127.0.0.1",
        "port" => rport,
        "user" => "root",
        "password" => "testrootpw"
      }
    })

    on_exit(fn -> Application.delete_env(:ops_center, :mariadb_hosts) end)

    assert :ok == wait_until(fn -> MariaDBAdmin.ping("seed-primary") end)
    assert :ok == wait_until(fn -> MariaDBAdmin.ping("seed-replica") end)

    assert :ok == MariaDBAdmin.ensure_replication_user("seed-primary", "repl", "ReplPw123456")
    _ = sql(pport, "CREATE DATABASE seedtest")
    _ = sql(pport, "CREATE TABLE seedtest.t (id INT PRIMARY KEY AUTO_INCREMENT, v VARCHAR(64))")
    _ = sql(pport, "INSERT INTO seedtest.t (v) VALUES ('seeded-row')")

    assert {:ok, pos} = MariaDBAdmin.seed_replica("seed-replica", "seed-primary")
    assert is_binary(pos)
    assert "seeded-row" == sql1(rport, "SELECT v FROM seedtest.t ORDER BY id LIMIT 1")

    assert :ok ==
             MariaDBAdmin.configure_replica(
               "seed-replica",
               "seed-primary",
               "repl",
               "ReplPw123456",
               pos
             )

    # A now-configured replica refuses destructive re-seeding.
    assert {:error, :replica_already_configured} ==
             MariaDBAdmin.seed_replica("seed-replica", "seed-primary")

    _ = sql(pport, "INSERT INTO seedtest.t (v) VALUES ('streamed-row')")

    assert :ok ==
             wait_until(fn ->
               if sql1(rport, "SELECT COUNT(*) FROM seedtest.t WHERE v = 'streamed-row'") == 1,
                 do: :ok,
                 else: :error
             end)
  end
end
