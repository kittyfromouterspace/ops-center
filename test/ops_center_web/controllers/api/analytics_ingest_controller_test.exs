defmodule OpsCenterWeb.Api.AnalyticsIngestControllerTest do
  @moduledoc """
  B-3261: the campaign analytics transport. Real capability grants through the
  real internal-API pipeline — no stubbed auth.
  """

  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Campaigns
  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.Domain.CampaignEvent
  alias OpsCenter.Factory

  @path "/api/internal/analytics"
  @shared "shared-fleet-bearer-for-analytics-tests"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @shared)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :internal_api_token, prev),
        else: Application.delete_env(:ops_center, :internal_api_token)
    end)

    :ok
  end

  defp grant(slug, server, opts \\ []) do
    {:ok, _grant, token} =
      CapabilityGrants.issue(Keyword.get(opts, :type, :runtime_heartbeat),
        subject: "#{slug}@#{server}",
        slug: slug,
        server_name: server,
        placement_name: Keyword.get(opts, :placement),
        capabilities: Keyword.get(opts, :capabilities, [:heartbeat_write])
      )

    token
  end

  defp campaign(project_slug) do
    {:ok, campaign} =
      Campaigns.create_campaign(
        Factory.build(:campaign, %{
          project_slug: project_slug,
          slug: "analytics-#{System.unique_integer([:positive])}"
        })
      )

    campaign
  end

  defp push_analytics(conn, token, body) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
    |> post(@path, Jason.encode!(body))
  end

  defp body(campaign, events) do
    %{"version" => 1, "campaign_slug" => campaign.slug, "events" => events}
  end

  defp event(ref), do: %{"source" => "app_metrics", "source_ref" => ref, "metric_key" => "blog_signups", "value" => 2}

  test "a grant push stores an event under the grant's project and is idempotent", %{conn: conn} do
    project_slug = "analytics-#{System.unique_integer([:positive])}"
    campaign = campaign(project_slug)
    token = grant(project_slug, "server4", placement: "app")

    conn = push_analytics(conn, token, body(campaign, [event("analytics-ref-1")]))
    assert %{"ok" => true, "stored" => 1} = json_response(conn, 202)

    conn = push_analytics(build_conn(), token, body(campaign, [event("analytics-ref-1")]))
    assert %{"ok" => true, "stored" => 1} = json_response(conn, 202)

    events = CampaignEvent.for_campaign!(campaign.id, authorize?: false)
    assert length(events) == 1
    assert hd(events).project_slug == project_slug
    assert hd(events).placement_name == "app"
  end

  test "a forged project in the payload is ignored and the campaign's project must match the grant",
       %{
         conn: conn
       } do
    a = "analytics-a-#{System.unique_integer([:positive])}"
    b = "analytics-b-#{System.unique_integer([:positive])}"
    campaign = campaign(b)
    token = grant(a, "server4")

    conn = push_analytics(conn, token, body(campaign, [event("ref-2")]))
    assert %{"error" => "project_mismatch"} = json_response(conn, 403)
    assert CampaignEvent.for_campaign!(campaign.id, authorize?: false) == []
  end

  test "the shared fleet bearer is refused", %{conn: conn} do
    project_slug = "analytics-#{System.unique_integer([:positive])}"
    campaign = campaign(project_slug)

    conn = push_analytics(conn, @shared, body(campaign, [event("ref-3")]))
    assert %{"error" => "grant_required"} = json_response(conn, 403)
  end

  test "a bad event rejects the whole batch", %{conn: conn} do
    project_slug = "analytics-#{System.unique_integer([:positive])}"
    campaign = campaign(project_slug)
    token = grant(project_slug, "server4")

    bad = "ref-4" |> event() |> Map.put("source", "not_a_source")
    conn = push_analytics(conn, token, body(campaign, [event("ref-4"), bad]))
    assert %{"error" => "invalid_payload"} = json_response(conn, 422)
    assert CampaignEvent.for_campaign!(campaign.id, authorize?: false) == []
  end

  test "unknown keys are ignored and enum strings are converted", %{conn: conn} do
    project_slug = "analytics-#{System.unique_integer([:positive])}"
    campaign = campaign(project_slug)
    token = grant(project_slug, "server4")

    event =
      "ref-5"
      |> event()
      |> Map.put("grain", "minute5")
      |> Map.put("class", "human")
      |> Map.put("trust", "first_party")
      |> Map.put("unknown_future_key", "ignored")

    conn = push_analytics(conn, token, body(campaign, [event]))
    assert %{"ok" => true, "stored" => 1} = json_response(conn, 202)

    stored = hd(CampaignEvent.for_campaign!(campaign.id, authorize?: false))
    assert stored.grain == :minute5
    assert stored.class == :human
    assert stored.trust == :first_party
    assert stored.project_slug == project_slug
  end
end
