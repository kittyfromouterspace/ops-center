defmodule OpsCenter.Infrastructure.RedisAclIntegrationTest do
  @moduledoc """
  B-5085: the redis role's ACL bootstrap script and RedisAdmin against real
  redis:7 containers (primary + replica). Excluded by default; run with

      mix test --include external_containers test/ops_center/infrastructure/redis_acl_integration_test.exs

  Containers use `--network host` bound to 127.0.0.1 on free ports, like
  mariadb_redis_integration_test.exs.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Infrastructure.RedisAdmin

  @moduletag :external_containers
  @moduletag timeout: 240_000

  @image "docker.io/library/redis:7-alpine"
  @script Path.expand("../../../infrastructure/roles/redis/files/opscenter-redis-acl.sh", __DIR__)
  @admin_pw "AdminPw0123456789"
  @repl_pw "ReplPw0123456789"

  setup_all do
    if System.find_executable("podman"), do: :ok, else: {:skip, "podman not available"}
  end

  setup do
    suffix = System.unique_integer([:positive])
    # Not ExUnit's tmp_dir: the container's redis user ends up owning the
    # data dirs, so only `podman unshare` can remove them.
    dir = Path.join(System.tmp_dir!(), "opscenter-redis-acl-#{suffix}")

    names = %{
      primary: "opscenter-test-redis-p-#{suffix}",
      replica: "opscenter-test-redis-r-#{suffix}"
    }

    on_exit(fn ->
      for {_, n} <- names, do: System.cmd("podman", ["rm", "-f", n], stderr_to_stdout: true)
      System.cmd("podman", ["unshare", "rm", "-rf", dir], stderr_to_stdout: true)
      Application.delete_env(:ops_center, :redis_hosts)
      Application.delete_env(:ops_center, :redis_admin_password)
    end)

    {:ok, names: names, dir: dir}
  end

  test "bootstrap closes default, project users survive a restart, replica syncs with its own user",
       %{names: names, dir: dir} do
    p_port = free_port()
    r_port = free_port()

    start_redis!(names.primary, Path.join(dir, "p"), p_port, nil)

    assert {"CHANGED\n", 0} = bootstrap(names.primary, p_port, "true")
    assert {"UNCHANGED\n", 0} = bootstrap(names.primary, p_port, "true")

    Application.put_env(:ops_center, :redis_hosts, %{
      "p" => %{"host" => "127.0.0.1", "port" => p_port},
      "r" => %{"host" => "127.0.0.1", "port" => r_port}
    })

    # No login: the default user is gone.
    assert {:error, {:redis, "NOAUTH" <> _}} = RedisAdmin.command("p", ["PING"], nil)

    Application.put_env(:ops_center, :redis_admin_password, @admin_pw)
    assert :ok = RedisAdmin.ping("p")

    assert :ok = RedisAdmin.set_acl_user("p", "app1", "AppPw1")
    assert {:ok, "PONG"} = RedisAdmin.command("p", ["PING"], {"app1", "AppPw1"})

    # Users survive a restart (aclfile + ACL SAVE).
    {_, 0} = System.cmd("podman", ["restart", names.primary], stderr_to_stdout: true)
    :ok = wait_until(fn -> RedisAdmin.ping("p") end)
    assert {:ok, "PONG"} = RedisAdmin.command("p", ["PING"], {"app1", "AppPw1"})

    # Replica logs in to the primary as opscenter-repl.
    start_redis!(names.replica, Path.join(dir, "r"), r_port, p_port)
    assert {_, 0} = bootstrap(names.replica, r_port, "true")

    :ok =
      wait_until(fn ->
        case RedisAdmin.info("r", "replication") do
          {:ok, %{"master_link_status" => "up" <> _}} -> :ok
          other -> other
        end
      end)

    # Project users are set on the replica directly too (ACLs do not replicate).
    assert :ok = RedisAdmin.set_acl_user("r", "app1", "AppPw1")
    assert {:ok, "PONG"} = RedisAdmin.command("r", ["PING"], {"app1", "AppPw1"})

    # Kill switch: ENFORCE=false opens default again, true closes it.
    assert {"CHANGED\n", 0} = bootstrap(names.primary, p_port, "false")
    assert {:ok, "PONG"} = RedisAdmin.command("p", ["PING"], nil)
    assert {"CHANGED\n", 0} = bootstrap(names.primary, p_port, "true")
    assert {:error, {:redis, "NOAUTH" <> _}} = RedisAdmin.command("p", ["PING"], nil)
  end

  test "the script refuses passwords that are not letters and digits", %{names: names} do
    {out, code} =
      System.cmd("sh", ["-c", "printf 'bad pw\\nok\\n' | sh #{@script} 2>&1"],
        env: script_env(names.primary, 1, "true"),
        stderr_to_stdout: true
      )

    assert code == 2
    assert out =~ "letters and digits"
    refute out =~ "bad pw"
  end

  defp start_redis!(name, dir, port, primary_port) do
    File.mkdir_p!(Path.join(dir, "data"))
    File.write!(Path.join(dir, "data/users.acl"), "")

    replica =
      if primary_port,
        do: "replicaof 127.0.0.1 #{primary_port}\nmasteruser opscenter-repl\nmasterauth #{@repl_pw}\n",
        else: ""

    File.write!(Path.join(dir, "redis.conf"), """
    bind 127.0.0.1
    port #{port}
    protected-mode yes
    dir /data
    appendonly yes
    aclfile /data/users.acl
    #{replica}
    """)

    {_, 0} =
      System.cmd(
        "podman",
        [
          "run",
          "-d",
          "--name",
          name,
          "--network",
          "host",
          "-v",
          "#{dir}/data:/data:Z",
          "-v",
          "#{dir}/redis.conf:/usr/local/etc/redis/redis.conf:ro",
          @image,
          "redis-server",
          "/usr/local/etc/redis/redis.conf"
        ],
        stderr_to_stdout: true
      )
  end

  defp bootstrap(name, port, enforce) do
    System.cmd("sh", ["-c", "printf '%s\\n%s\\n' \"$A\" \"$R\" | sh #{@script}"],
      env: [{"A", @admin_pw}, {"R", @repl_pw} | script_env(name, port, enforce)]
    )
  end

  defp script_env(name, port, enforce) do
    [
      {"REDIS_CONTAINER", name},
      {"REDIS_BIND", "127.0.0.1"},
      {"REDIS_PORT", to_string(port)},
      {"ADMIN_USER", "opscenter-admin"},
      {"REPL_USER", "opscenter-repl"},
      {"ENFORCE", enforce}
    ]
  end

  defp free_port do
    {:ok, listen} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    port
  end

  defp wait_until(fun, attempts \\ 30) do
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
end
