defmodule OpsCenter.Domain.FleetControlSetEnvironmentTest do
  @moduledoc """
  B-57: set_project_environment marks an existing project test, live or
  neither (admin only, audited), within the B-5260 link rules; get_env shows
  the effective APP_ENV / NODE_ENV and where it comes from.
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.Project
  alias OpsCenter.Environments
  alias OpsCenter.Factory

  require Ash.Query

  setup do
    {:ok, admin: Factory.create!(:admin), user: Factory.create!(:user)}
  end

  defp run(action, params, actor) do
    FleetControl
    |> Ash.ActionInput.for_action(action, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp by_slug(slug), do: Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one!(authorize?: false)

  defp audit_rows(project) do
    OperatorAction
    |> Ash.Query.filter(project_id == ^project.id and action_type == :project_environment_set)
    |> Ash.read!(authorize?: false)
  end

  describe "set_project_environment" do
    test "a non-admin is refused", %{user: user} do
      p = Factory.create!(:project)

      assert {:error, %Forbidden{}} =
               run(:set_project_environment, %{project: p.slug, environment: "test"}, user)

      assert by_slug(p.slug).environment == nil
    end

    test "an admin marks a lone project test, then live, then clears it", %{admin: admin} do
      p = Factory.create!(:project, %{stack: :laravel, database_name: "appdb"})

      assert {:ok, message} =
               run(:set_project_environment, %{project: p.slug, environment: "test"}, admin)

      assert message =~ "test"
      assert message =~ "APP_ENV=staging"
      assert by_slug(p.slug).environment == :test

      assert {:ok, _} =
               run(:set_project_environment, %{project: p.slug, environment: "live"}, admin)

      assert by_slug(p.slug).environment == :live

      assert {:ok, _} = run(:set_project_environment, %{project: p.slug, environment: nil}, admin)
      assert by_slug(p.slug).environment == nil
    end

    test "a custom test name is set, and cleared when the project leaves test", %{admin: admin} do
      p = Factory.create!(:project, %{stack: :laravel, database_name: "appdb"})

      assert {:ok, message} =
               run(
                 :set_project_environment,
                 %{project: p.slug, environment: "test", name: "stage"},
                 admin
               )

      assert message =~ "APP_ENV=stage"
      assert by_slug(p.slug).app_environment_name == "stage"

      assert {:ok, message} =
               run(:set_project_environment, %{project: p.slug, environment: "live"}, admin)

      assert message =~ "cleared"
      assert %{environment: :live, app_environment_name: nil} = by_slug(p.slug)
    end

    test "a name without environment test is refused", %{admin: admin} do
      p = Factory.create!(:project)

      for env <- ["live", nil] do
        assert {:error, error} =
                 run(
                   :set_project_environment,
                   %{project: p.slug, environment: env, name: "stage"},
                   admin
                 )

        assert Exception.message(error) =~ "only"
      end

      assert by_slug(p.slug).app_environment_name == nil
    end

    test "an invalid name is refused", %{admin: admin} do
      p = Factory.create!(:project)

      assert {:error, _} =
               run(
                 :set_project_environment,
                 %{project: p.slug, environment: "test", name: "Bad Name"},
                 admin
               )

      assert %{environment: nil, app_environment_name: nil} = by_slug(p.slug)
    end

    test "add_project takes a test name", %{admin: admin} do
      server = Factory.create!(:server)

      params = %{
        slug: "shop-test",
        name: "Shop test",
        repo: "git@github.com:example-org/shop.git",
        stack: "phoenix",
        target_servers: [server.name],
        environment: "test",
        app_environment_name: "stage"
      }

      assert {:ok, _} = run(:add_project, params, admin)
      assert %{environment: :test, app_environment_name: "stage"} = by_slug("shop-test")
    end

    test "each change writes an audit row with its outcome", %{admin: admin} do
      p = Factory.create!(:project)

      assert {:ok, _} =
               run(:set_project_environment, %{project: p.slug, environment: "test"}, admin)

      assert [row] = audit_rows(p)
      assert row.outcome == :ok
      assert row.actor_id == admin.id
      assert row.reason =~ "test"
    end

    test "an unknown environment is refused", %{admin: admin} do
      p = Factory.create!(:project)

      assert {:error, error} =
               run(:set_project_environment, %{project: p.slug, environment: "prod"}, admin)

      assert Exception.message(error) =~ "test, live"
      assert by_slug(p.slug).environment == nil
    end

    test "an unknown project is refused", %{admin: admin} do
      assert {:error, error} =
               run(:set_project_environment, %{project: "nope", environment: "test"}, admin)

      assert Exception.message(error) =~ "nope"
    end

    test "a linked test project can't leave test", %{admin: admin} do
      t = Factory.create!(:project)
      l = Factory.create!(:project)
      {:ok, _} = Environments.link(t.slug, l.slug)

      for env <- ["live", nil] do
        assert {:error, error} =
                 run(:set_project_environment, %{project: t.slug, environment: env}, admin)

        assert Exception.message(error) =~ "unlink"
      end

      assert by_slug(t.slug).environment == :test
      assert [_ | _] = audit_rows(t)
      assert Enum.all?(audit_rows(t), &(&1.outcome == :error))
    end

    test "a linked live project can't leave live", %{admin: admin} do
      t = Factory.create!(:project)
      l = Factory.create!(:project)
      {:ok, _} = Environments.link(t.slug, l.slug)

      for env <- ["test", nil] do
        assert {:error, error} =
                 run(:set_project_environment, %{project: l.slug, environment: env}, admin)

        assert Exception.message(error) =~ "unlink"
      end

      assert by_slug(l.slug).environment == :live
    end
  end

  describe "get_env shows the effective environment variable" do
    test "a laravel test project: APP_ENV=staging from the environment", %{admin: admin} do
      p =
        Factory.create!(:project, %{stack: :laravel, database_name: "appdb", environment: :test})

      assert {:ok, out} = run(:get_env, %{project: p.slug}, admin)
      assert out =~ "APP_ENV=staging (environment test, default)"
    end

    test "a laravel test project with a custom name", %{admin: admin} do
      p =
        Factory.create!(:project, %{
          stack: :laravel,
          database_name: "appdb",
          environment: :test,
          app_environment_name: "stage"
        })

      assert {:ok, out} = run(:get_env, %{project: p.slug}, admin)
      assert out =~ "APP_ENV=stage (environment test, custom name)"
    end

    test "a laravel project without environment: APP_ENV=production by default", %{admin: admin} do
      p = Factory.create!(:project, %{stack: :laravel, database_name: "appdb"})
      assert {:ok, out} = run(:get_env, %{project: p.slug}, admin)
      assert out =~ "APP_ENV=production (default)"
    end

    test "a nextjs test project: NODE_ENV=production in every environment", %{admin: admin} do
      p = Factory.create!(:project, %{stack: :nextjs, database_name: "appdb", environment: :test})
      assert {:ok, out} = run(:get_env, %{project: p.slug}, admin)
      assert out =~ "NODE_ENV=production (every environment)"
    end

    test "a phoenix project shows no environment line", %{admin: admin} do
      p = Factory.create!(:project, %{stack: :phoenix})
      assert {:ok, out} = run(:get_env, %{project: p.slug}, admin)
      refute out =~ "APP_ENV="
      refute out =~ "NODE_ENV="
    end
  end
end
