defmodule OpsCenter.Infrastructure.MariaDBRedisIntegrationTest do
  @moduledoc """
  Live MariaDB/Redis client proof against podman containers
  (B-4732). Excluded by default (`:external_containers` tag — this suite
  needs podman + host networking, NOT Erlang distribution peers, so the
  `:integration` tag reserved for distribution tests must not be used
  here; see test/test_helper.exs and IntegrationTagMeaningTest). Run
  explicitly:

      mix test --include external_containers test/ops_center/infrastructure/mariadb_redis_integration_test.exs

  Containers run with `--network host` (rootless pasta networking is
  broken on the dev host) bound to 127.0.0.1 on ephemeral ports.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Infrastructure.MariaDBAdmin
  alias OpsCenter.Infrastructure.RedisAdmin

  @moduletag :external_containers
  @moduletag timeout: 240_000

  setup_all do
    if System.find_executable("podman") do
      :ok
    else
      {:skip, "podman not available"}
    end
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

  test "MariaDB: ping, create database+users, list, drop" do
    port = free_port()
    name = "opscenter-test-mariadb-#{System.unique_integer([:positive])}"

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
          "--bind-address=127.0.0.1"
        ],
        stderr_to_stdout: true
      )

    on_exit(fn -> podman_rm(name) end)

    Application.put_env(:ops_center, :mariadb_hosts, %{
      "testhost" => %{
        "host" => "127.0.0.1",
        "port" => port,
        "user" => "root",
        "password" => "testrootpw"
      }
    })

    on_exit(fn -> Application.delete_env(:ops_center, :mariadb_hosts) end)

    assert :ok == wait_until(fn -> MariaDBAdmin.ping("testhost") end)

    assert :ok ==
             MariaDBAdmin.create_database(
               "testhost",
               "appdb",
               "appuser",
               "AppPw123456",
               "RoPw123456"
             )

    assert {:ok, dbs} = MariaDBAdmin.list_databases("testhost")
    assert Enum.any?(dbs, &(&1["name"] == "appdb"))

    assert :ok == MariaDBAdmin.drop_database("testhost", "appdb", "appuser")
    assert {:ok, dbs} = MariaDBAdmin.list_databases("testhost")
    refute Enum.any?(dbs, &(&1["name"] == "appdb"))
  end

  test "Redis: ping, ACL user lifecycle, AUTH works for the new user" do
    port = free_port()
    name = "opscenter-test-redis-#{System.unique_integer([:positive])}"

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
          "docker.io/library/redis:7-alpine",
          "redis-server",
          "--port",
          Integer.to_string(port),
          "--bind",
          "127.0.0.1",
          "--protected-mode",
          "no",
          "--appendonly",
          "no"
        ],
        stderr_to_stdout: true
      )

    on_exit(fn -> podman_rm(name) end)

    Application.put_env(:ops_center, :redis_hosts, %{
      "testhost" => %{"host" => "127.0.0.1", "port" => port}
    })

    on_exit(fn -> Application.delete_env(:ops_center, :redis_hosts) end)

    assert :ok == wait_until(fn -> RedisAdmin.ping("testhost") end)
    assert :ok == RedisAdmin.set_acl_user("testhost", "myapp", "MyPw123456")

    assert {:ok, users} = RedisAdmin.acl_users("testhost")
    assert "myapp" in users

    assert {:ok, "PONG"} = RedisAdmin.command("testhost", ["PING"], {"myapp", "MyPw123456"})
    assert {:ok, %{"maxmemory" => _}} = RedisAdmin.info("testhost", "memory")

    assert :ok == RedisAdmin.del_acl_user("testhost", "myapp")
    assert {:ok, users} = RedisAdmin.acl_users("testhost")
    refute "myapp" in users
  end
end
