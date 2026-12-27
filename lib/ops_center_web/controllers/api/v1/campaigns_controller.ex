defmodule OpsCenterWeb.Api.V1.CampaignsController do
  @moduledoc """
  Read-only JSON surface for campaigns in flight (B-3262).

  Plain JSON rather than JSON:API because this is the same composite shape the
  LiveView renders: stage, one metric and the latest activity. Writes stay in
  `OpsCenter.Campaigns` behind LiveView and MCP.
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.Campaigns

  def index(conn, _params) do
    json(conn, %{
      "campaigns" => Enum.map(Campaigns.list_campaigns(actor: conn.assigns.current_user), &serialize/1)
    })
  end

  def show(conn, %{"slug" => slug}) do
    case Enum.find(Campaigns.list_campaigns(actor: conn.assigns.current_user), &(&1.slug == slug)) do
      nil ->
        conn
        |> put_status(:not_found)
        |> json(%{"error" => "campaign not found"})

      campaign ->
        json(conn, %{"campaign" => serialize(campaign)})
    end
  end

  defp serialize(campaign) do
    %{
      "slug" => campaign.slug,
      "name" => campaign.name,
      "project_slug" => campaign.project_slug,
      "family" => campaign.family,
      "stage" => Atom.to_string(campaign.stage),
      "mode" => Atom.to_string(campaign.mode),
      "paused" => campaign.paused,
      "blocked" => campaign.blocked,
      "primary_metric_key" => campaign.primary_metric_key,
      "stage_entered_at" => campaign.stage_entered_at
    }
  end
end
