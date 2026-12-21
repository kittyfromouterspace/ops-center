defmodule OpsCenter.Domain.FleetControlProjectsTest do
  @moduledoc """
  B-5108: an admin adds, provisions and builds a tenant project over MCP,
  without an rpc shell in the control plane.
  """
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import ExUnit.CaptureLog

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.ProvisionWorker

  require Ash.Query

  @sha "483b4778da41469d270877b2ba49452f9c6e39c6"

  setup do
    admin = Factory.create!(:admin)
    user = Factory.create!(:user)
    server = Factory.create!(:server)

    previous = Application.get_env(:ops_center, :provisioning_break_glass_until)
    on_exit(fn -> Application.put_env(:ops_center, :provisioning_break_glass_until, previous) end)
    Application.delete_env(:ops_center, :provisioning_break_glass_until)

    {:ok, admin: admin, user: user, server: server}
  end

  defp run(action, params, actor) do
    FleetControl
    |> Ash.ActionInput.for_action(action, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp project_by_slug(slug) do
    Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one!(authorize?: false)
  end

  defp add_params(server, overrides \\ %{}) do
    Map.merge(
      %{
        slug: "ops_center_agent",
        name: "Agents",
        repo: "git@github.com:example-org/ops-center-agent.git",
        stack: "phoenix",
        target_servers: [server.name],
        branch: "v1.1.0-rc.1",
        memory_mb: 4096
      },
      overrides
    )
  end

  defp open_window do
    Application.put_env(
      :ops_center,
      :provisioning_break_glass_until,
      DateTime.shift(DateTime.utc_now(), hour: 1)
    )
  end

  describe "add_project" do
    test "a non-admin is refused", %{user: user, server: server} do
      assert {:error, %Forbidden{}} = run(:add_project, add_params(server), user)
      assert project_by_slug("ops_center_agent") == nil
    end

    test "creates the project with the given fields", %{admin: admin, server: server} do
      assert {:ok, message} = run(:add_project, add_params(server), admin)
      assert message =~ "ops_center_agent"

      project = project_by_slug("ops_center_agent")
      assert project.name == "Agents"
      assert project.repo == "git@github.com:example-org/ops-center-agent.git"
      assert project.stack == :phoenix
      assert project.target_servers == [server.name]
      assert project.branch == "v1.1.0-rc.1"
      assert project.memory_mb == 4096
      assert project.port == 4000
      assert project.database_name == "ops_center_agent"
      refute project.provisioned
    end

    test "refuses a slug that is not a plain identifier", %{admin: admin, server: server} do
      assert {:error, _} = run(:add_project, add_params(server, %{slug: "Bad Slug;rm"}), admin)
    end

    test "refuses a server that is not registered", %{admin: admin, server: server} do
      assert {:error, error} =
               run(:add_project, add_params(server, %{target_servers: ["no-such-server"]}), admin)

      assert Exception.message(error) =~ "no-such-server"
      assert project_by_slug("ops_center_agent") == nil
    end

    test "refuses a slug that already exists", %{admin: admin, server: server} do
      assert {:ok, _} = run(:add_project, add_params(server), admin)
      assert {:error, _} = run(:add_project, add_params(server, %{name: "Again"}), admin)
    end
  end

  describe "provision_project" do
    setup %{admin: admin, server: server} do
      {:ok, _} = run(:add_project, add_params(server), admin)
      {:ok, project: project_by_slug("ops_center_agent")}
    end

    test "a non-admin is refused", %{user: user} do
      open_window()

      assert {:error, %Forbidden{}} =
               run(:provision_project, %{project: "ops_center_agent"}, user)

      refute_enqueued(worker: ProvisionWorker)
    end

    test "is refused and logged while no break-glass window is open", %{admin: admin} do
      log =
        capture_log(fn ->
          assert {:error, error} = run(:provision_project, %{project: "ops_center_agent"}, admin)
          assert Exception.message(error) =~ "break-glass"
        end)

      assert log =~ "ProvisioningGate: REFUSED"
      refute_enqueued(worker: ProvisionWorker)
    end

    test "enqueues the worker inside the window (legacy ssh mode)", %{
      admin: admin,
      project: project
    } do
      # B-1: the default `ansible` mode checks the database first
      # (provision_ansible_mode_test.exs); this covers the ssh path's enqueue.
      previous = Application.get_env(:ops_center, :database_provisioning)
      on_exit(fn -> Application.put_env(:ops_center, :database_provisioning, previous) end)
      Application.put_env(:ops_center, :database_provisioning, :ssh)
      open_window()

      assert {:ok, _} =
               run(
                 :provision_project,
                 %{project: "ops_center_agent", pg_extensions: ["vector"]},
                 admin
               )

      assert_enqueued(
        worker: ProvisionWorker,
        args: %{"project_id" => project.id, "pg_extensions" => ["vector"]}
      )
    end

    test "refuses an extension outside the allowlist", %{admin: admin} do
      open_window()

      assert {:error, error} =
               run(
                 :provision_project,
                 %{project: "ops_center_agent", pg_extensions: ["plpython3u"]},
                 admin
               )

      assert Exception.message(error) =~ "plpython3u"
      refute_enqueued(worker: ProvisionWorker)
    end

    test "refuses an unknown project", %{admin: admin} do
      open_window()
      assert {:error, _} = run(:provision_project, %{project: "nope"}, admin)
    end
  end

  describe "build_project" do
    setup %{admin: admin, server: server} do
      {:ok, _} = run(:add_project, add_params(server), admin)
      {:ok, project: project_by_slug("ops_center_agent")}
    end

    test "a non-admin is refused", %{user: user} do
      assert {:error, %Forbidden{}} =
               run(
                 :build_project,
                 %{project: "ops_center_agent", sha: @sha, ref: "v1.1.0-rc.1"},
                 user
               )
    end

    test "refuses anything but a full commit sha", %{admin: admin} do
      for bad <- ["483b477", String.upcase(@sha), @sha <> "0", "main"] do
        assert {:error, _} =
                 run(:build_project, %{project: "ops_center_agent", sha: bad, ref: "main"}, admin)
      end
    end

    test "queues the build and records the desired source ref", %{admin: admin, project: project} do
      assert {:ok, _} =
               run(
                 :build_project,
                 %{project: "ops_center_agent", sha: @sha, ref: "v1.1.0-rc.1"},
                 admin
               )

      assert [%{source_ref: @sha, source_branch: "v1.1.0-rc.1"}] =
               BuildQueue
               |> Ash.Query.filter(project_id == ^project.id)
               |> Ash.read!(authorize?: false)

      intent =
        ProjectIntent
        |> Ash.Query.filter(project_id == ^project.id)
        |> Ash.read_one!(authorize?: false)

      assert intent.desired_source_ref == @sha
    end
  end
end
