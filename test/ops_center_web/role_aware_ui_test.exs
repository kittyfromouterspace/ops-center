defmodule OpsCenterWeb.RoleAwareUiTest do
  @moduledoc """
  B-5398: role gating happens before the click. The sidebar shows a page only
  when it opens for the user, a page shows an action only when the user may
  run it, and campaigns are scoped to the missions the user can see.

  Roles: admin; `:user` with `USER_ROLE_SCOPE=fleet` (a fleet operator);
  `:user` with the default member scope (scoped like a tenant, B-4846); and a
  mission user.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Campaigns
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenterWeb.Nav

  setup do
    prev = Application.get_env(:ops_center, :user_role_scope)
    Application.delete_env(:ops_center, :user_role_scope)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :user_role_scope, prev),
        else: Application.delete_env(:ops_center, :user_role_scope)
    end)

    project = Factory.create!(:project, %{slug: "role-#{System.unique_integer([:positive])}"})
    %{project: project}
  end

  defp fleet_scope!, do: Application.put_env(:ops_center, :user_role_scope, :fleet)

  defp member!(project, platform_role, role \\ :member) do
    user = Factory.create!(:user, %{platform_role: platform_role})

    ProjectMembership.add_member!(%{project_id: project.id, user_id: user.id, role: role},
      authorize?: false
    )

    user
  end

  defp sidebar_hrefs(user) do
    for s <- Nav.sections(user, Nav.load(user)), i <- s.items, do: i.href
  end

  defp assert_opens(conn, user, href) do
    case conn |> log_in_user(user) |> live(href) do
      {:ok, _view, _html} ->
        :ok

      other ->
        flunk("#{href} does not open for #{user.platform_role}: #{inspect(other, limit: 3)}")
    end
  end

  describe "sidebar and page agree" do
    test "every sidebar page opens for an admin", %{conn: conn} do
      admin = Factory.create!(:admin)
      for href <- sidebar_hrefs(admin), do: assert_opens(conn, admin, href)
    end

    test "every sidebar page opens for a fleet-scoped user", %{conn: conn} do
      fleet_scope!()
      user = Factory.create!(:user)
      for href <- sidebar_hrefs(user), do: assert_opens(conn, user, href)
    end

    test "every sidebar page opens for a member-scoped user", %{conn: conn, project: project} do
      user = member!(project, :user)
      for href <- sidebar_hrefs(user), do: assert_opens(conn, user, href)
    end

    test "every sidebar page opens for a mission user", %{conn: conn, project: project} do
      user = member!(project, :mission_user)
      for href <- sidebar_hrefs(user), do: assert_opens(conn, user, href)
    end

    test "a member-scoped user sees their missions, Deployments, Logs and Personal", %{
      project: project
    } do
      user = member!(project, :user)

      assert sidebar_hrefs(user) == [
               "/missions/#{project.slug}",
               "/deployments",
               "/logs",
               "/notifications",
               "/security"
             ]
    end

    test "a fleet-scoped user sees no admin-only page" do
      fleet_scope!()
      hrefs = sidebar_hrefs(Factory.create!(:user))

      for admin_only <- ~w(/approvals /audit /reboot-waves /users /settings /secrets) do
        refute admin_only in hrefs, "#{admin_only} is admin-only"
      end

      assert "/servers" in hrefs
    end
  end

  describe "admin pages are gated before they mount" do
    for path <- ~w(/users /settings /secrets) do
      test "#{path} is in the admin live session" do
        %{phoenix_live_view: {_view, _action, _opts, live_session}} =
          Phoenix.Router.route_info(OpsCenterWeb.Router, "GET", unquote(path), "")

        assert live_session.name == :admin_routes
      end
    end

    test "a fleet-scoped user opening /settings is sent away", %{conn: conn} do
      fleet_scope!()

      assert {:error, {:redirect, %{to: "/"}}} =
               conn |> log_in_user(Factory.create!(:user)) |> live(~p"/settings")
    end
  end

  describe "campaigns are scoped to the missions a user can see" do
    setup %{project: project} do
      other = Factory.create!(:project, %{slug: "other-#{System.unique_integer([:positive])}"})

      {:ok, mine} =
        Campaigns.create_campaign(Factory.build(:campaign, %{name: "Mine campaign", project_slug: project.slug}))

      {:ok, theirs} =
        Campaigns.create_campaign(Factory.build(:campaign, %{name: "Theirs campaign", project_slug: other.slug}))

      %{mine: mine, theirs: theirs}
    end

    test "a mission user sees only their own missions' campaigns", %{
      conn: conn,
      project: project,
      mine: mine,
      theirs: theirs
    } do
      user = member!(project, :mission_user)
      {:ok, _view, html} = conn |> log_in_user(user) |> live(~p"/campaigns")

      assert html =~ mine.name
      refute html =~ theirs.name
    end

    test "another mission's campaign page is not found", %{
      conn: conn,
      project: project,
      theirs: theirs
    } do
      user = member!(project, :mission_user)

      assert {:error, {:live_redirect, %{to: "/campaigns"}}} =
               conn |> log_in_user(user) |> live(~p"/campaigns/#{theirs.slug}")
    end

    test "list_campaigns/1 with an actor keeps only visible missions", %{
      project: project,
      mine: mine,
      theirs: theirs
    } do
      user = member!(project, :mission_user)
      ids = user |> then(&Campaigns.list_campaigns(actor: &1)) |> Enum.map(& &1.id)

      assert mine.id in ids
      refute theirs.id in ids
    end

    test "the campaigns API answers with the key owner's missions only", %{
      conn: conn,
      project: project,
      mine: mine,
      theirs: theirs
    } do
      user = member!(project, :mission_user)
      key = OpsCenter.Accounts.ApiKey.create!(user.id, %{label: "test"}, authorize?: false)
      token = Ash.Resource.get_metadata(key, :plaintext_api_key)
      conn = put_req_header(conn, "authorization", "Bearer #{token}")

      slugs =
        conn
        |> get(~p"/api/v1/campaigns")
        |> json_response(200)
        |> Map.fetch!("campaigns")
        |> Enum.map(& &1["slug"])

      assert mine.slug in slugs
      refute theirs.slug in slugs

      assert conn
             |> recycle()
             |> put_req_header("authorization", "Bearer #{token}")
             |> get(~p"/api/v1/campaigns/#{theirs.slug}")
             |> json_response(404)
    end

    test "an admin sees every campaign", %{mine: mine, theirs: theirs} do
      ids =
        :admin
        |> Factory.create!()
        |> then(&Campaigns.list_campaigns(actor: &1))
        |> Enum.map(& &1.id)

      assert mine.id in ids
      assert theirs.id in ids
    end
  end

  describe "admin-only actions are hidden from others" do
    test "Run backup is hidden from a fleet-scoped user", %{conn: conn} do
      fleet_scope!()

      {:ok, view, _} =
        conn |> log_in_user(Factory.create!(:user)) |> live(~p"/databases?tab=backups")

      refute has_element?(view, "#backup-run")
    end

    test "an admin sees Run backup", %{conn: conn} do
      {:ok, view, _} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/databases?tab=backups")

      assert has_element?(view, "#backup-run")
    end

    test "server actions are hidden from a fleet-scoped user", %{conn: conn} do
      fleet_scope!()
      server = Factory.create!(:server, %{status: :online})

      {:ok, view, _} =
        conn |> log_in_user(Factory.create!(:user)) |> live(~p"/servers/#{server.id}")

      refute has_element?(view, "#server-drain")
      refute has_element?(view, "#server-bring-online")
    end

    test "Mission Control hides verdict forms and Approvals links from a fleet-scoped user", %{
      conn: conn
    } do
      fleet_scope!()
      {:ok, _view, html} = conn |> log_in_user(Factory.create!(:user)) |> live(~p"/")

      refute html =~ ~s(phx-submit="label")
      refute html =~ ~s(href="/approvals")
    end

    test "the campaign verdict form is hidden from a member who does not manage the mission", %{
      conn: conn,
      project: project
    } do
      {:ok, campaign} =
        Campaigns.create_campaign(Factory.build(:campaign, %{project_slug: project.slug}))

      user = member!(project, :mission_user, :viewer)
      {:ok, view, _} = conn |> log_in_user(user) |> live(~p"/campaigns/#{campaign.slug}")

      refute has_element?(view, "#verdict-form")
    end
  end

  describe "incident actions" do
    setup do
      alert = Factory.create!(:alert)

      {:ok, incident} =
        OpsCenter.Domain.Incident.create(
          %{
            alert_id: alert.id,
            opened_at: DateTime.utc_now(),
            resolved_at: DateTime.utc_now(),
            mttr_seconds: 60,
            rule_module: "Elixir.OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh",
            scope_key: "host-a",
            series_key: "role-aware-#{System.unique_integer([:positive])}",
            severity_peak: :warning,
            draft_markdown: "# Incident",
            project_id: alert.project_id,
            category: :capacity
          },
          authorize?: false
        )

      %{incident: incident}
    end

    test "Publish and Discard are hidden from a fleet-scoped user", %{
      conn: conn,
      incident: incident
    } do
      fleet_scope!()

      {:ok, view, _} =
        conn |> log_in_user(Factory.create!(:user)) |> live(~p"/incidents/#{incident.id}")

      refute has_element?(view, ~s([phx-click="publish"]))
      refute has_element?(view, ~s([phx-click="discard"]))
    end

    test "an admin sees Publish", %{conn: conn, incident: incident} do
      {:ok, view, _} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/incidents/#{incident.id}")

      assert has_element?(view, ~s([phx-click="publish"]))
    end
  end

  describe "step-up" do
    test "removing the GitHub App needs a recent TOTP confirmation" do
      assert "remove_github_app" in Map.fetch!(
               OpsCenterWeb.StepUp.guarded(),
               OpsCenterWeb.SettingsLive
             )
    end
  end
end
