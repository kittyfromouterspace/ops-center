defmodule OpsCenter.Domain.AlertVisibilityTest do
  @moduledoc """
  Who sees which alert (B-2316), and the board filters.

  Full-access roles (`admin`, `user`) see the whole board — the fleet-wide
  access model (`Project`, the coding-agent service `Access`). A `mission_user` sees the
  alerts of the projects it belongs to: the ones a project OWNS and the ones it
  is AFFECTED by (an unowned alert on a host it runs on). Platform alerts with
  no affected project stay with the full-access roles.
  """
  # async: false — mutates the global :user_role_scope app env (B-4846).
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertAffectedProject
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory

  defp mission_user!(projects) do
    user =
      :user
      |> Factory.create!()
      |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
      |> Ash.update!()

    for p <- projects do
      ProjectMembership.add_member!(%{project_id: p.id, user_id: user.id, role: :member},
        authorize?: false
      )
    end

    user
  end

  defp alert!(name, type, attrs) do
    Alert.create!(
      Map.merge(%{service_name: name, alert_type: type, status: :active, message: name}, attrs),
      authorize?: false
    )
  end

  defp link!(alert, project, via) do
    Ash.create!(AlertAffectedProject, %{alert_id: alert.id, project_id: project.id, via: via}, authorize?: false)
  end

  defp names(opts) do
    {:ok, alerts} = Ash.read(Alert, Keyword.put_new(opts, :action, :active))
    alerts |> Enum.map(& &1.service_name) |> Enum.sort()
  end

  defp names(args, opts) do
    Alert
    |> Ash.Query.for_read(:active, args, opts)
    |> Ash.read!()
    |> Enum.map(& &1.service_name)
    |> Enum.sort()
  end

  setup do
    mine = Factory.create!(:project)
    neighbour = Factory.create!(:project)

    owned = alert!("owned", :dep_outdated, %{project_id: mine.id, category: :dependencies})
    link!(owned, mine, :owner)

    host = alert!("server4", :disk_high, %{category: :capacity})
    link!(host, mine, :host)
    link!(host, neighbour, :host)

    other = alert!("other", :app_degraded, %{project_id: neighbour.id, category: :availability})
    link!(other, neighbour, :owner)

    _platform =
      alert!("vendor/erlang/currency", :vendor_artifact_stale, %{category: :host_updates})

    %{mine: mine, neighbour: neighbour}
  end

  test "a mission_user sees owned + host-affected alerts of its projects, nothing else", %{
    mine: mine
  } do
    member = mission_user!([mine])
    assert names(actor: member) == ["owned", "server4"]
  end

  test "a mission_user with no membership sees nothing" do
    assert names(actor: mission_user!([])) == []
  end

  test "full-access roles see the whole board, platform alerts included" do
    all = ["other", "owned", "server4", "vendor/erlang/currency"]
    assert names(actor: Factory.create!(:admin)) == all

    # B-4846: a :user is a fleet operator only with USER_ROLE_SCOPE=fleet; by
    # default it is a tenant and sees only its projects' alerts.
    assert names(actor: Factory.create!(:user)) == []
    Application.put_env(:ops_center, :user_role_scope, :fleet)
    on_exit(fn -> Application.delete_env(:ops_center, :user_role_scope) end)
    assert names(actor: Factory.create!(:user)) == all
  end

  describe "filters" do
    setup do
      %{admin: Factory.create!(:admin)}
    end

    test "project = owned or affected", %{admin: admin, mine: mine} do
      assert names(%{project: mine.slug}, actor: admin) == ["owned", "server4"]
    end

    test "owned_only narrows project to the agent's batch", %{admin: admin, mine: mine} do
      assert names(%{project: mine.slug, owned_only: true}, actor: admin) == ["owned"]
    end

    test "category", %{admin: admin} do
      assert names(%{category: :capacity}, actor: admin) == ["server4"]
    end

    test "project + category compose", %{admin: admin, mine: mine} do
      assert names(%{project: mine.slug, category: :dependencies}, actor: admin) == ["owned"]
    end

    test "filters never widen the policy", %{neighbour: neighbour, mine: mine} do
      member = mission_user!([mine])
      assert names(%{project: neighbour.slug}, actor: member) == ["server4"]
    end
  end
end
