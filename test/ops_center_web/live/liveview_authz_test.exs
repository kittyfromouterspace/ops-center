defmodule OpsCenterWeb.LiveViewAuthzTest do
  @moduledoc """
  B-4847: LiveView write events must be authorized as the signed-in user, not
  run privileged behind a UI flag. Pause/resume/pin of the reconciler intent,
  triggering a vault backup and recording a human campaign verdict are
  operator actions.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Campaigns
  alias OpsCenter.Domain.CampaignActivity
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory

  setup do
    prev = Application.get_env(:ops_center, :user_role_scope)
    Application.delete_env(:ops_center, :user_role_scope)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :user_role_scope, prev),
        else: Application.delete_env(:ops_center, :user_role_scope)
    end)

    project = Factory.create!(:project, %{slug: "lvauthz-#{System.unique_integer([:positive])}"})

    {:ok, _} =
      ProjectIntent.upsert_for_project(
        %{project_id: project.id, desired_version: "abc123", replica_servers: [], paused: false},
        authorize?: false
      )

    %{project: project}
  end

  defp member!(project, role, platform_role) do
    user = Factory.create!(:user, %{platform_role: platform_role})

    ProjectMembership.add_member!(%{project_id: project.id, user_id: user.id, role: role},
      authorize?: false
    )

    user
  end

  defp intent(project), do: ProjectIntent.for_project!(project.id, authorize?: false)

  describe "reconciler intent" do
    for platform_role <- [:user, :mission_user] do
      test "a #{platform_role} project owner cannot pause, resume or pin", %{
        conn: conn,
        project: project
      } do
        user = member!(project, :owner, unquote(platform_role))
        {:ok, view, _} = conn |> log_in_user(user) |> live(~p"/missions/#{project.slug}")

        render_click(view, "pause_intent", %{})
        refute intent(project).paused

        render_click(view, "pin_version", %{"hash" => "deadbeef"})
        assert intent(project).desired_version == "abc123"
      end
    end

    test "an admin can pause", %{conn: conn, project: project} do
      {:ok, view, _} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions/#{project.slug}")

      render_click(view, "pause_intent", %{})
      assert intent(project).paused
    end

    test "a :user that is not a member cannot open the mission", %{conn: conn, project: project} do
      assert {:error, {_redirect, _}} =
               conn |> log_in_user(Factory.create!(:user)) |> live(~p"/missions/#{project.slug}")
    end
  end

  describe "backups" do
    test "a non-admin operator cannot trigger a vault backup", %{conn: conn} do
      Application.put_env(:ops_center, :user_role_scope, :fleet)

      {:ok, view, _} =
        conn |> log_in_user(Factory.create!(:user)) |> live(~p"/databases?tab=backups")

      html = render_click(view, "trigger-backup", %{})
      refute html =~ "Backup started"
      assert html =~ "Only an admin can start a backup."
    end
  end

  describe "campaign verdict" do
    setup %{project: project} do
      {:ok, campaign} =
        Campaigns.create_campaign(
          Factory.build(:campaign, %{
            slug: "lvauthz-#{System.unique_integer([:positive])}",
            project_slug: project.slug
          })
        )

      %{campaign: campaign}
    end

    defp verdicts(campaign) do
      campaign.id
      |> CampaignActivity.for_campaign!(authorize?: false)
      |> Enum.filter(&(&1.action == :verdict))
    end

    test "a member who does not manage the mission cannot record a human verdict", %{
      conn: conn,
      project: project,
      campaign: campaign
    } do
      user = member!(project, :member, :user)
      {:ok, view, _} = conn |> log_in_user(user) |> live(~p"/campaigns/#{campaign.slug}")

      # B-5398: the form is hidden; the handler still refuses a forged event.
      refute has_element?(view, "#verdict-form")
      render_hook(view, "verdict", %{"summary" => "ship it"})
      assert verdicts(campaign) == []
    end

    test "an admin can", %{conn: conn, campaign: campaign} do
      {:ok, view, _} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/campaigns/#{campaign.slug}")

      view |> form("#verdict-form", %{"summary" => "ship it"}) |> render_submit()
      assert [_] = verdicts(campaign)
    end
  end
end
