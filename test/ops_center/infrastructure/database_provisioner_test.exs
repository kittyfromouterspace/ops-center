defmodule OpsCenter.Infrastructure.DatabaseProvisionerTest do
  @moduledoc """
  B-4732: provisioning orchestration against fake admin modules
  (message-passing fakes recording calls). Live MariaDB/Redis
  behaviour is covered by the :integration suite.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.DatabaseProvisioner

  require Ash.Query

  defmodule FakeMariaDB do
    @moduledoc false
    def host_names, do: ["compute1", "compute2"]

    # Hosts that take writes (not replicating, read_only off); a test may
    # narrow it with :fake_writable_hosts.
    def writable_hosts, do: Application.get_env(:ops_center, :fake_writable_hosts, host_names())

    def create_database(server, db, user, password, ro_password) do
      send(test_pid(), {:fake_mariadb_create, server, db, user, password, ro_password})
      :ok
    end

    def drop_database(server, db, user) do
      send(test_pid(), {:fake_mariadb_drop, server, db, user})
      :ok
    end

    def ensure_replication_user(server, user, password) do
      send(test_pid(), {:fake_repl_user, server, user, password})
      :ok
    end

    def seed_replica(replica, primary) do
      send(test_pid(), {:fake_seed_replica, replica, primary})
      {:ok, "0-1-42"}
    end

    def configure_replica(replica, primary, user, password, pos) do
      send(test_pid(), {:fake_configure_replica, replica, primary, user, password, pos})
      :ok
    end

    defp test_pid, do: Application.fetch_env!(:ops_center, :fake_admin_pid)
  end

  defmodule FakeRedis do
    @moduledoc false
    def host_names, do: ["compute1", "compute2"]

    def set_acl_user(server, user, password) do
      send(test_pid(), {:fake_redis_acl, server, user, password})
      :ok
    end

    def del_acl_user(server, user) do
      send(test_pid(), {:fake_redis_del, server, user})
      :ok
    end

    defp test_pid, do: Application.fetch_env!(:ops_center, :fake_admin_pid)
  end

  setup do
    Application.put_env(:ops_center, :fake_admin_pid, self())

    on_exit(fn ->
      Application.delete_env(:ops_center, :fake_admin_pid)
      Application.delete_env(:ops_center, :fake_writable_hosts)
    end)

    :ok
  end

  defp fakes, do: [mariadb_admin: FakeMariaDB, redis_admin: FakeRedis]

  defp bind_db_password!(slug) do
    key = "db_pw_#{slug}"

    :ok = Secret.set_secret("system", key, "pw123", "provisioner test", authorize?: false)

    {:ok, _} =
      ContainerBinding.create_binding(
        %{
          project_slug: slug,
          env_var_name: "DB_PASSWORD",
          secret_service: "system",
          secret_key: key
        },
        authorize?: false
      )

    :ok
  end

  test "laravel project: MariaDB db+user (pw from binding), ro secret stored, Redis ACL + binding created" do
    project =
      Factory.create!(:project, %{
        slug: "prov-#{System.unique_integer([:positive])}",
        stack: :laravel,
        database_name: "appdb",
        target_servers: ["compute2"]
      })

    bind_db_password!(project.slug)

    assert {:ok, %{mariadb: %{server: "compute2", database: "appdb"}, redis: %{server: "compute2"}}} =
             DatabaseProvisioner.provision(project, fakes())

    assert_received {:fake_mariadb_create, "compute2", "appdb", slug, "pw123", ro_pw}
    assert slug == project.slug
    assert is_binary(ro_pw) and byte_size(ro_pw) > 20
    assert_received {:fake_redis_acl, "compute2", slug, redis_pw}
    assert is_binary(redis_pw) and byte_size(redis_pw) > 20

    # ACL is applied to every configured Redis host (replica-promotion
    # safety — ACL state does not reliably replicate in Redis 7).
    assert_received {:fake_redis_acl, "compute1", ^slug, ^redis_pw}

    # RO password persisted as a secret under the system service.
    {:ok, ro} =
      Secret
      |> Ash.Query.filter(service == "system" and key == ^"db_ro_password_#{slug}")
      |> Ash.read_one(authorize?: false)

    assert ro

    # REDIS_PASSWORD binding created for the guest env.
    {:ok, bindings} =
      ContainerBinding
      |> Ash.Query.filter(project_slug == ^slug and env_var_name == "REDIS_PASSWORD")
      |> Ash.read(authorize?: false)

    assert length(bindings) == 1
  end

  test "bootstrap_replication: repl user -> seed -> configure, pos threaded through" do
    assert {:ok, %{replica: "compute2", primary: "compute1", repl_user: "repl", gtid_pos: "0-1-42"}} =
             DatabaseProvisioner.bootstrap_replication(
               "compute2",
               "compute1",
               "ReplPw123",
               fakes()
             )

    assert_received {:fake_repl_user, "compute1", "repl", "ReplPw123"}
    assert_received {:fake_seed_replica, "compute2", "compute1"}

    assert_received {:fake_configure_replica, "compute2", "compute1", "repl", "ReplPw123", "0-1-42"}
  end

  test "laravel project on postgresql: Redis user, no MariaDB call (B-5085)" do
    project =
      Factory.create!(:project, %{
        slug: "prov-#{System.unique_integer([:positive])}",
        stack: :laravel,
        database_name: "appdb",
        target_servers: ["compute1"],
        config: %{"db_engine" => "postgresql"}
      })

    assert DatabaseProvisioner.needed?(project)

    assert {:ok, %{mariadb: :skipped_engine, redis: %{server: "compute1"}}} =
             DatabaseProvisioner.provision(project, fakes())

    refute_received {:fake_mariadb_create, _, _, _, _, _}
    slug = project.slug
    assert_received {:fake_redis_acl, "compute1", ^slug, _}
    assert_received {:fake_redis_acl, "compute2", ^slug, _}
  end

  test "needed?/1: MariaDB engine or a Redis stack (B-5085)" do
    assert DatabaseProvisioner.needed?(%{stack: :laravel, config: %{}})
    assert DatabaseProvisioner.needed?(%{stack: :flask, config: %{}})
    assert DatabaseProvisioner.needed?(%{stack: :phoenix, config: %{"db_engine" => "mariadb"}})
    refute DatabaseProvisioner.needed?(%{stack: :phoenix, config: %{}})
  end

  test "phoenix project: both legs skipped, no admin calls" do
    project = Factory.create!(:project, %{slug: "prov-#{System.unique_integer([:positive])}"})

    assert {:ok, %{mariadb: :skipped_engine, redis: :skipped_stack}} =
             DatabaseProvisioner.provision(project, fakes())

    refute_received {:fake_mariadb_create, _, _, _, _, _}
    refute_received {:fake_redis_acl, _, _, _}
  end

  test "mariadb project without DB_PASSWORD binding fails loudly" do
    project =
      Factory.create!(:project, %{
        slug: "prov-#{System.unique_integer([:positive])}",
        stack: :laravel,
        database_name: "appdb",
        target_servers: ["compute1"]
      })

    assert {:error, :missing_db_password_binding} =
             DatabaseProvisioner.provision(project, fakes())
  end

  test "home_server picks first configured target, else first configured host" do
    project = %Project{target_servers: ["nope", "compute2"]}
    assert {:ok, "compute2"} = DatabaseProvisioner.home_server(project, ["compute1", "compute2"])

    project = %Project{target_servers: ["nope"]}
    assert {:ok, "compute1"} = DatabaseProvisioner.home_server(project, ["compute1", "compute2"])
    assert {:error, :no_data_host_configured} = DatabaseProvisioner.home_server(project, [])
  end

  describe "SQL writes go to a writable host only" do
    defp sql_project do
      project =
        Factory.create!(:project, %{
          slug: "prov-w-#{System.unique_integer([:positive])}",
          stack: :laravel,
          database_name: "appdb",
          config: %{"db_engine" => "mysql"},
          target_servers: ["compute2"]
        })

      bind_db_password!(project.slug)
      project
    end

    test "a project placed on the replica host gets its database on the primary" do
      Application.put_env(:ops_center, :fake_writable_hosts, ["compute1"])
      project = sql_project()

      assert {:ok, %{mariadb: %{server: "compute1"}}} =
               DatabaseProvisioner.provision(project, fakes())

      assert_received {:fake_mariadb_create, "compute1", "appdb", _, _, _}
      refute_received {:fake_mariadb_create, "compute2", _, _, _, _}
    end

    test "no writable host: an error, and no write anywhere" do
      Application.put_env(:ops_center, :fake_writable_hosts, [])
      project = sql_project()

      assert {:error, :no_writable_sql_host} = DatabaseProvisioner.provision(project, fakes())
      refute_received {:fake_mariadb_create, _, _, _, _, _}
    end

    test "deprovision drops on the writable host too" do
      Application.put_env(:ops_center, :fake_writable_hosts, ["compute1"])
      project = sql_project()

      assert :ok =
               project
               |> DatabaseProvisioner.deprovision(fakes())
               |> then(fn
                 {:ok, _} -> :ok
                 other -> other
               end)

      assert_received {:fake_mariadb_drop, "compute1", "appdb", _}
      refute_received {:fake_mariadb_drop, "compute2", _, _}
    end
  end
end
