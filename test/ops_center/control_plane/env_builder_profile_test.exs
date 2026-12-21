defmodule OpsCenter.ControlPlane.EnvBuilderProfileTest do
  @moduledoc """
  B-4732: per-stack env profiles. Phoenix output is byte-identical to
  the pre-profile core map (asserted spot-for-spot); other stacks get
  their framework-native keys and MariaDB connection env.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Database
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory

  defp bind_db_password!(slug) do
    key = "db_pw_#{slug}_#{System.unique_integer([:positive])}"

    :ok = Secret.set_secret("system", key, "pw123", "profile test", authorize?: false)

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

  defp project!(stack, attrs \\ %{}) do
    slug = "prof-#{System.unique_integer([:positive])}"

    Factory.create!(
      :project,
      Map.merge(
        %{
          slug: slug,
          stack: stack,
          database_name: "appdb",
          domain: "app.example.org",
          config: %{}
        },
        attrs
      )
    )
  end

  describe "phoenix (legacy default, unchanged)" do
    test "PHX core + ecto:// DATABASE_URL, no DB_* discrete keys" do
      project = project!(:phoenix)
      bind_db_password!(project.slug)

      env = EnvBuilder.build_map(project, "server4")

      assert env["PHX_SERVER"] == "true"
      assert env["PHX_HOST"] == "app.example.org"
      assert env["PORT"] == "4000"
      assert env["DATABASE_URL"] =~ "ecto://#{project.slug}:pw123@172.20.4.1:6432/appdb"
      refute Map.has_key?(env, "DB_CONNECTION")
      refute Map.has_key?(env, "NODE_ENV")
      refute Map.has_key?(env, "REDIS_USERNAME")
    end
  end

  describe "laravel (MariaDB)" do
    test "discrete DB_* + mysql:// URL, no PHX/cluster keys, port stamped 8080" do
      project = project!(:laravel)
      assert project.port == 8080
      bind_db_password!(project.slug)

      env = EnvBuilder.build_map(project, "server4")

      assert env["PORT"] == "8080"
      assert env["APP_URL"] == "https://app.example.org"
      # The runtime (ops-center/runtime >= 1.1.1) defines this channel: UDP
      # syslog to SYSLOG_HOST. Laravel's own `syslog` is local; the guest has none.
      assert env["LOG_CHANNEL"] == "opscenter"
      assert env["DB_CONNECTION"] == "mysql"
      assert env["DB_HOST"] == "172.20.4.1"
      assert env["DB_PORT"] == "3306"
      assert env["DB_DATABASE"] == "appdb"
      assert env["DB_USERNAME"] == project.slug
      assert env["DB_PASSWORD"] == "pw123"
      assert env["DATABASE_URL"] == "mysql://#{project.slug}:pw123@172.20.4.1:3306/appdb"
      assert env["REDIS_HOST"] == "172.20.4.1"
      assert env["REDIS_PORT"] == "6379"
      assert env["REDIS_USERNAME"] == project.slug
      refute Map.has_key?(env, "PHX_SERVER")
      refute Map.has_key?(env, "PHX_HOST")
      refute Map.has_key?(env, "RELEASE_NODE")
    end
  end

  describe "php_plain (MariaDB)" do
    test "DB_SERVER/DB_NAME shim names emitted alongside DB_*" do
      project = project!(:php_plain)
      bind_db_password!(project.slug)

      env = EnvBuilder.build_map(project, "server4")
      assert env["REDIS_USERNAME"] == project.slug

      assert env["DB_SERVER"] == "172.20.4.1"
      assert env["DB_NAME"] == "appdb"
      assert env["DB_CONNECTION"] == "mysql"
      refute Map.has_key?(env, "APP_URL")
    end
  end

  describe "nextjs (MariaDB via Prisma)" do
    test "NODE_ENV + HOSTNAME + mysql:// URL, port stamped 3000" do
      project = project!(:nextjs)
      assert project.port == 3000
      bind_db_password!(project.slug)

      env = EnvBuilder.build_map(project, "server4")

      assert env["NODE_ENV"] == "production"
      assert env["HOSTNAME"] == "0.0.0.0"
      assert env["REDIS_USERNAME"] == project.slug
      assert env["DATABASE_URL"] =~ "mysql://#{project.slug}:pw123@172.20.4.1:3306/appdb"
      refute Map.has_key?(env, "PHX_SERVER")
    end
  end

  describe "flask (PostgreSQL default)" do
    test "postgresql:// scheme, PYTHONUNBUFFERED, port stamped 8000, explicit mariadb override wins" do
      project = project!(:flask)
      assert project.port == 8000
      bind_db_password!(project.slug)

      env = EnvBuilder.build_map(project, "server4")
      assert env["PYTHONUNBUFFERED"] == "1"
      assert env["REDIS_USERNAME"] == project.slug
      assert env["DATABASE_URL"] =~ "postgresql://#{project.slug}:pw123@172.20.4.1:6432/appdb"

      mariadb_project =
        project!(:flask, %{config: %{"db_engine" => "mariadb"}})

      bind_db_password!(mariadb_project.slug)
      mariadb_env = EnvBuilder.build_map(mariadb_project, "server4")
      assert mariadb_env["DATABASE_URL"] =~ "mysql://"
      assert mariadb_env["DB_CONNECTION"] == "mysql"
    end
  end

  describe "static (database-free)" do
    test "creates without database_name; env is minimal" do
      slug = "prof-#{System.unique_integer([:positive])}"

      {:ok, project} =
        Project.create(
          %{
            name: slug,
            slug: slug,
            repo: "example-org/site",
            domain: "site.example.org",
            stack: :static
          },
          authorize?: false
        )

      assert project.port == 8080
      env = EnvBuilder.build_map(project, "server4")
      assert env["PORT"] == "8080"
      refute Map.has_key?(env, "DATABASE_URL")
      refute Map.has_key?(env, "PHX_SERVER")
    end
  end

  describe "database requirement validation" do
    test "laravel without database_name is refused" do
      slug = "prof-#{System.unique_integer([:positive])}"

      assert {:error, %Ash.Error.Invalid{} = error} =
               Project.create(
                 %{
                   name: slug,
                   slug: slug,
                   repo: "example-org/app",
                   domain: "app.example.org",
                   stack: :laravel
                 },
                 authorize?: false
               )

      assert Exception.message(error) =~ "database_name"
    end
  end

  describe "Database.engine" do
    test "defaults to postgresql and accepts mariadb" do
      {:ok, pg} =
        Database.create(%{name: "pg-#{System.unique_integer([:positive])}"}, authorize?: false)

      assert pg.engine == :postgresql

      {:ok, maria} =
        Database.create(
          %{name: "maria-#{System.unique_integer([:positive])}", engine: :mariadb},
          authorize?: false
        )

      assert maria.engine == :mariadb
    end
  end
end
