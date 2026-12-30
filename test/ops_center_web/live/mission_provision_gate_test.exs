defmodule OpsCenterWeb.MissionProvisionGateTest do
  @moduledoc """
  B-1448 (SEC-09/SEC-10): the host-privileged provisioning path is suspended
  behind an explicit, time-limited break-glass window, enforced at BOTH the
  LiveView event and the Oban worker. Project deploy permission alone must not
  reach it.
  """
  use OpsCenterWeb.ConnCase
  use Oban.Testing, repo: OpsCenter.Repo

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.ProvisioningGate
  alias OpsCenter.Jobs.ProvisionWorker

  setup do
    prev = Application.get_env(:ops_center, :provisioning_break_glass_until)

    on_exit(fn ->
      if is_nil(prev) do
        Application.delete_env(:ops_center, :provisioning_break_glass_until)
      else
        Application.put_env(:ops_center, :provisioning_break_glass_until, prev)
      end
    end)

    :ok
  end

  defp add_membership!(user, project, role) do
    ProjectMembership
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project.id,
        user_id: user.id,
        role: role
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  defp open_window!(minutes) do
    Application.put_env(
      :ops_center,
      :provisioning_break_glass_until,
      DateTime.shift(DateTime.utc_now(), minute: minutes)
    )
  end

  test "gate is closed by default, opens within a window, expires by clock" do
    Application.delete_env(:ops_center, :provisioning_break_glass_until)
    refute ProvisioningGate.active?()

    open_window!(-1)
    refute ProvisioningGate.active?(), "an expired window must not stay open"

    open_window!(30)
    assert ProvisioningGate.active?()
  end

  test "an ordinary project operator with deploy permission is refused and no Oban job is inserted",
       %{conn: conn} do
    Application.delete_env(:ops_center, :provisioning_break_glass_until)

    user = Factory.create!(:user)

    project =
      Factory.create!(:project, %{slug: "prov-gate-a", name: "Prov Gate A", port: 4000})

    # :owner grants can_deploy — the exact permission that used to gate this.
    add_membership!(user, project, :owner)

    {:ok, view, _html} =
      conn
      |> log_in_user(user)
      |> live(~p"/missions/#{project.slug}")

    html = render_click(view, "provision")

    assert html =~ "Only an admin can provision a mission."
    refute_enqueued worker: ProvisionWorker
  end

  test "an infrastructure admin is still refused without an open break-glass window",
       %{conn: conn} do
    Application.delete_env(:ops_center, :provisioning_break_glass_until)

    admin = Factory.create!(:admin)
    project = Factory.create!(:project, %{slug: "prov-gate-b", name: "Prov Gate B", port: 4000})

    {:ok, view, _html} =
      conn
      |> log_in_user(admin)
      |> live(~p"/missions/#{project.slug}")

    html = render_click(view, "provision")

    assert html =~ "Provisioning is closed."
    refute_enqueued worker: ProvisionWorker
  end

  test "an infrastructure admin inside an open window passes the UI gate and enqueues the job",
       %{conn: conn} do
    open_window!(30)

    admin = Factory.create!(:admin)
    project = Factory.create!(:project, %{slug: "prov-gate-c", name: "Prov Gate C", port: 4000})

    {:ok, view, _html} =
      conn
      |> log_in_user(admin)
      |> live(~p"/missions/#{project.slug}")

    html = render_click(view, "provision")

    assert html =~ "Provisioning started for"
    assert_enqueued worker: ProvisionWorker, args: %{"project_id" => project.id}
  end

  test "the worker refuses independently of the UI (the job args are the only input)" do
    Application.delete_env(:ops_center, :provisioning_break_glass_until)
    project = Factory.create!(:project, %{slug: "prov-gate-d", name: "Prov Gate D", port: 4000})

    assert {:error, :provisioning_break_glass_closed} =
             perform_job(ProvisionWorker, %{"project_id" => project.id})
  end
end
