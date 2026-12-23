defmodule OpsCenter.Domain.FleetControlEnvironmentsTest do
  @moduledoc "B-5260: test/live environments over MCP (admin only)."
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory

  require Ash.Query

  setup do
    {:ok, admin: Factory.create!(:admin), user: Factory.create!(:user), server: Factory.create!(:server)}
  end

  defp run(action, params, actor) do
    FleetControl
    |> Ash.ActionInput.for_action(action, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp by_slug(slug), do: Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one!(authorize?: false)

  describe "add_project with environment" do
    test "creates a live project directly", %{admin: admin, server: server} do
      params = %{
        slug: "shop",
        name: "Shop",
        repo: "git@github.com:example-org/shop.git",
        stack: "phoenix",
        target_servers: [server.name],
        environment: "live"
      }

      assert {:ok, message} = run(:add_project, params, admin)
      assert message =~ "live"
      assert by_slug("shop").environment == :live
    end

    test "refuses an unknown environment", %{admin: admin, server: server} do
      params = %{
        slug: "shop",
        name: "Shop",
        repo: "git@github.com:example-org/shop.git",
        stack: "phoenix",
        target_servers: [server.name],
        environment: "prod"
      }

      assert {:error, _} = run(:add_project, params, admin)
      assert by_slug("shop") == nil
    end
  end

  describe "link_environments / unlink_environments" do
    test "a non-admin is refused", %{user: user} do
      t = Factory.create!(:project)
      l = Factory.create!(:project)
      assert {:error, %Forbidden{}} = run(:link_environments, %{test: t.slug, live: l.slug}, user)
      assert {:error, %Forbidden{}} = run(:unlink_environments, %{live: l.slug}, user)
    end

    test "an admin links and unlinks a pair", %{admin: admin} do
      t = Factory.create!(:project)
      l = Factory.create!(:project)

      assert {:ok, message} = run(:link_environments, %{test: t.slug, live: l.slug}, admin)
      assert message =~ t.slug and message =~ l.slug
      assert by_slug(l.slug).environment_of == t.slug

      assert {:ok, message} = run(:unlink_environments, %{live: l.slug}, admin)
      assert message =~ "unlinked"
      assert by_slug(l.slug).environment_of == nil
    end

    test "a refused link returns the reason", %{admin: admin} do
      p = Factory.create!(:project)
      assert {:error, error} = run(:link_environments, %{test: p.slug, live: p.slug}, admin)
      assert Exception.message(error) =~ "same project"
    end
  end
end
