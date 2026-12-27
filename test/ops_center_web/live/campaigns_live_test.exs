defmodule OpsCenterWeb.CampaignsLiveTest do
  @moduledoc "B-3262: the campaign band, fleet index and timeline drill-down."

  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Campaigns
  alias OpsCenter.Factory

  defp project do
    Factory.create!(:project, %{
      slug: "campaign-view-#{System.unique_integer([:positive])}",
      name: "Campaign View"
    })
  end

  defp campaign(project) do
    n = System.unique_integer([:positive])

    {:ok, campaign} =
      Campaigns.create_campaign(
        Factory.build(:campaign, %{
          slug: "campaign-view-#{n}",
          name: "Blog content campaign #{n}",
          project_slug: project.slug
        })
      )

    campaign
  end

  test "the fleet index lists campaigns in flight", %{conn: conn} do
    project = project()
    campaign = campaign(project)

    {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/campaigns")

    assert has_element?(view, "#campaigns-index")
    assert has_element?(view, "#campaign-card-#{campaign.slug}")
    assert has_element?(view, "#refresh-campaigns")
  end

  test "the drill-down has a streamed timeline, lanes and a human verdict form", %{conn: conn} do
    project = project()
    campaign = campaign(project)

    {:ok, _} =
      Campaigns.emit_event(%{
        campaign_id: campaign.id,
        source: :app_metrics,
        source_ref: "view-test-#{System.unique_integer([:positive])}",
        project_slug: project.slug,
        metric_key: "blog_signups",
        value: Decimal.new("1"),
        trust: :first_party
      })

    {:ok, view, _html} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/campaigns/#{campaign.slug}")

    assert has_element?(view, "#campaign-detail")
    assert has_element?(view, "#campaign-timeline")
    assert has_element?(view, "#lane-code")
    assert has_element?(view, "#lane-approvals")
    assert has_element?(view, "#lane-app-kpis")
    assert has_element?(view, "#lane-traffic")
    assert has_element?(view, "#lane-external")
    assert has_element?(view, "#verdict-form")
    assert has_element?(view, "#refresh-campaign")
  end

  test "the mission overview shows the campaigns band beside families", %{conn: conn} do
    project = project()
    campaign = campaign(project)

    {:ok, view, _html} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions/#{project.slug}")

    assert has_element?(view, "#campaigns-in-flight")
    assert has_element?(view, "#campaign-#{campaign.slug}")
    assert has_element?(view, "#mission-progress")
  end

  test "an unknown campaign redirects to the index", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/campaigns"}}} =
             conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/campaigns/does-not-exist")
  end
end
