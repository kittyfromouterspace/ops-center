defmodule OpsCenter.Infrastructure.DatabaseProvisioner do
  @moduledoc """
  Provisions a project's data-plane resources (B-4732):

    * MariaDB database + app user (+ read-only user for the agent
      query surface) on the project's home host, when the project's
      engine is MariaDB (`EnvBuilder.db_engine_of/1`).
    * Redis ACL user for stacks that use Redis (laravel/php_plain/
      nextjs/flask), applied to **every** configured Redis host —
      ACL state does not reliably replicate in Redis 7, so after a
      replica promotion the new master must already have the user.
      Password stored as a project secret and bound as
      `REDIS_PASSWORD`.

  Passwords come from the existing binding layer: `DB_PASSWORD` is
  resolved through `ContainerSecretResolver` (ProvisionWorker stores it
  before this runs), so MariaDB credentials and guest env can never
  diverge. The read-only MariaDB password is generated per provision
  and stored as the `db_ro_password` secret (rotation = re-provision
  via `MariaDBAdmin.rotate_password/3` by an operator; CREATE USER IF
  NOT EXISTS deliberately does not rotate silently).

  Admin modules are injectable (`:mariadb_admin`, `:redis_admin`
  opts) so orchestration is unit-testable without live servers;
  the real clients are integration-tested against podman containers.

  `ProvisionWorker` calls this after secret storage; failures are
  logged, not fatal — hosts may legitimately be unconfigured on a
  fresh install (the provisioner is idempotent and re-runnable).
  """

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.ContainerSecretResolver
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.MariaDBAdmin
  alias OpsCenter.Infrastructure.RedisAdmin

  require Logger

  @redis_stacks [:laravel, :php_plain, :nextjs, :flask]

  @doc """
  True when the project needs host-service provisioning: a MariaDB
  database, or a Redis ACL user for a stack that uses Redis (B-5085 —
  whatever its database engine).
  """
  @spec needed?(map()) :: boolean()
  def needed?(project) do
    EnvBuilder.db_engine_of(project) == :mariadb or EnvBuilder.stack_of(project) in @redis_stacks
  end

  @spec provision(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def provision(project, opts \\ []) do
    # --- MariaDB --------------------------------------------------------------
    mariadb = Keyword.get(opts, :mariadb_admin, MariaDBAdmin)
    redis = Keyword.get(opts, :redis_admin, RedisAdmin)

    with {:ok, maria} <- provision_mariadb(project, mariadb),
         {:ok, red} <- provision_redis(project, redis) do
      {:ok, %{mariadb: maria, redis: red}}
    end
  end

  @spec deprovision(map(), keyword()) :: :ok | {:error, term()}

  def deprovision(project, opts \\ []) do
    mariadb = Keyword.get(opts, :mariadb_admin, MariaDBAdmin)
    redis = Keyword.get(opts, :redis_admin, RedisAdmin)

    results = [
      deprovision_mariadb(project, mariadb),
      deprovision_redis(project, redis)
    ]

    case Enum.reject(results, &(&1 == :ok)) do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  @doc """
  Bootstrap MariaDB replication from `primary` to `replica`
  (operator-run, B-4732 follow-up): ensure the replication user on the
  primary, seed the replica from a locked dump, then wire
  CHANGE MASTER at the captured GTID position. The replica must be
  unconfigured (fresh) — seeding is destructive there (RESET MASTER +
  dump load) and refuses otherwise. Requires MariaDB client binaries
  on this host (see `MariaDBAdmin.seed_replica/3`). Intended at
  first-boot bring-up, before projects onboard; `provision/2` does not
  call this. Operator entry point: `mix ops_center.db.bootstrap_replication`.
  """
  @spec bootstrap_replication(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def bootstrap_replication(replica, primary, repl_password, opts \\ []) do
    mariadb = Keyword.get(opts, :mariadb_admin, MariaDBAdmin)
    repl_user = Keyword.get(opts, :repl_user, "repl")

    with :ok <- mariadb.ensure_replication_user(primary, repl_user, repl_password),
         {:ok, pos} <- mariadb.seed_replica(replica, primary),
         :ok <- mariadb.configure_replica(replica, primary, repl_user, repl_password, pos) do
      {:ok, %{replica: replica, primary: primary, repl_user: repl_user, gtid_pos: pos}}
    end
  end

  defp provision_mariadb(project, mariadb) do
    if EnvBuilder.db_engine_of(project) == :mariadb do
      with {:ok, server} <- sql_home(project, mariadb),
           {:ok, password} <- db_password(project) do
        ro_password = generate_password()

        case mariadb.create_database(
               server,
               project.database_name,
               project.slug,
               password,
               ro_password
             ) do
          :ok ->
            store_ro_password(project.slug, ro_password)
            {:ok, %{server: server, database: project.database_name}}

          {:error, _} = error ->
            error
        end
      end
    else
      {:ok, :skipped_engine}
    end
  end

  defp deprovision_mariadb(project, mariadb) do
    if EnvBuilder.db_engine_of(project) == :mariadb and is_binary(project.database_name) do
      case sql_home(project, mariadb) do
        # --- Redis ------------------------------------------------------------------
        {:ok, server} -> mariadb.drop_database(server, project.database_name, project.slug)
        {:error, _} = error -> error
      end
    else
      :ok
    end
  end

  defp store_ro_password(slug, password) do
    Secret.set_secret(
      "system",
      "db_ro_password_#{slug}",
      password,
      "MariaDB read-only user password (agent query)",
      authorize?: false
    )
  end

  defp provision_redis(project, redis) do
    if EnvBuilder.stack_of(project) in @redis_stacks do
      hosts = redis.host_names()

      with {:ok, home} <- home_server(project, hosts),
           {:ok, password} <- redis_password(project) do
        # Apply to every configured host, not just home: after a replica
        # promotion the new master must already carry the ACL user, and
        # Redis 7 does not reliably replicate ACL state (proven live —
        # see docs/profiles.md). A non-home failure is logged but does
        # not fail provisioning (the replica may legitimately be down
        # during a fresh sequential bring-up; re-provision converges).
        results =
          Map.new(hosts, fn host -> {host, redis.set_acl_user(host, project.slug, password)} end)

        case results[home] do
          :ok ->
            for {host, {:error, reason}} <- results, host != home do
              Logger.warning(
                "DatabaseProvisioner: Redis ACL apply failed on non-home host #{host} for #{project.slug}: #{inspect(reason)}"
              )
            end

            {:ok, %{server: home, acl_user: project.slug, hosts: results}}

          {:error, _} = error ->
            error
        end
      end
    else
      {:ok, :skipped_stack}
    end
  end

  defp deprovision_redis(project, redis) do
    if EnvBuilder.stack_of(project) in @redis_stacks do
      hosts = redis.host_names()

      case home_server(project, hosts) do
        {:ok, home} ->
          results =
            Map.new(hosts, fn host -> {host, redis.del_acl_user(host, project.slug)} end)

          case results[home] do
            :ok -> :ok
            {:error, _} = error -> error
          end

        {:error, _} = error ->
          error
      end
    else
      :ok
    end
  end

  defp redis_password(project) do
    {env_file, bundle} = ContainerSecretResolver.resolve_split(project.slug)

    case env_file["REDIS_PASSWORD"] || bundle["REDIS_PASSWORD"] do
      password when is_binary(password) and password != "" ->
        {:ok, password}

      _ ->
        password = generate_password()

        with :ok <-
               Secret.set_secret(project.slug, "redis_password", password, "Redis ACL password", authorize?: false),

             # --- shared -----------------------------------------------------------------

             {:ok, _} <-
               ContainerBinding.create_binding(
                 %{
                   project_slug: project.slug,
                   env_var_name: "REDIS_PASSWORD",
                   secret_service: project.slug,
                   secret_key: "redis_password",
                   description: "Redis ACL password",
                   is_active: true
                 },
                 authorize?: false
               ) do
          {:ok, password}
        end
    end
  end

  defp db_password(project) do
    {env_file, bundle} = ContainerSecretResolver.resolve_split(project.slug)

    case env_file["DB_PASSWORD"] || bundle["DB_PASSWORD"] do
      password when is_binary(password) and password != "" -> {:ok, password}
      _ -> {:error, :missing_db_password_binding}
    end
  end

  # SQL DDL goes only to a host that takes writes: never to a replica
  # (a database there is missing on the primary and an errant GTID on top).
  # Among several writable hosts the usual home rule decides, as before.
  defp sql_home(project, mariadb) do
    case mariadb.writable_hosts() do
      [] -> {:error, :no_writable_sql_host}
      hosts -> home_server(project, hosts)
    end
  end

  @doc """
  The project's home data host: first target server that is a configured
  host, else the first configured host (sorted). Pure given the host list.
  """
  @spec home_server(map(), [String.t()]) :: {:ok, String.t()} | {:error, :no_data_host_configured}
  def home_server(project, configured_hosts) do
    targets = Map.get(project, :target_servers) || []

    server =
      Enum.find(targets, &(&1 in configured_hosts)) ||
        Enum.find(configured_hosts, fn _ -> true end)

    case server do
      nil -> {:error, :no_data_host_configured}
      server -> {:ok, server}
    end
  end

  defp generate_password do
    24 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  end
end
