defmodule OpsCenterWeb.CampaignsLive do
  @moduledoc """
  Fleet index of campaigns in flight (B-3262).

  Read-only: the campaign object and its stages are owned by `OpsCenter.Campaigns`.
  """

  use OpsCenterWeb, :live_view

  alias OpsCenter.Campaigns
  alias OpsCenter.PubSub.Broadcaster

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Broadcaster.subscribe(:campaigns)

    {:ok,
     socket
     |> assign(:page_title, "Campaigns")
     |> load_campaigns()}
  end

  @impl true
  def handle_event("refresh", _params, socket), do: {:noreply, load_campaigns(socket)}

  @impl true
  def handle_info(_message, socket), do: {:noreply, load_campaigns(socket)}

  defp load_campaigns(socket) do
    assign(socket, :campaigns, Campaigns.list_campaigns(actor: socket.assigns.current_user))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="campaigns-index" class="space-y-6">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h1 class="text-lg font-bold tracking-wider uppercase text-primary glow-cyan">
            Campaigns in flight
          </h1>
          <p class="text-xs text-base-content/50">
            stage · one metric each · code, approvals and signals on one timeline
          </p>
        </div>
        <button
          id="refresh-campaigns"
          phx-click="refresh"
          class="btn btn-xs btn-ghost hover:text-primary transition-colors"
        >
          <.icon name="hero-arrow-path" class="w-3 h-3" /> Refresh
        </button>
      </div>

      <div class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
        <div
          :if={@campaigns == []}
          class="cyber-card p-6 text-sm text-base-content/40 italic"
        >
          No campaign is in flight. Register one to start tracking it here.
        </div>
        <div
          :for={campaign <- @campaigns}
          id={"campaign-card-#{campaign.slug}"}
          class="cyber-card p-4 hover:border-primary/40 transition-colors"
        >
          <div class="flex items-start justify-between gap-3">
            <div class="min-w-0">
              <h2 class="text-sm font-bold text-primary font-mono truncate">{campaign.name}</h2>
              <p class="text-xs text-base-content/50 font-mono">{campaign.project_slug}</p>
            </div>
            <span class="badge badge-sm badge-outline">
              {campaign.stage |> Atom.to_string() |> String.upcase()}
            </span>
          </div>
          <div class="flex flex-wrap gap-1 my-3">
            <span class="badge badge-xs badge-ghost">{campaign.mode}</span>
            <span :if={campaign.paused} class="badge badge-xs badge-error">paused</span>
            <span :if={campaign.blocked} class="badge badge-xs badge-warning">blocked</span>
            <span class="badge badge-xs badge-info">{campaign.primary_metric_key || "no metric"}</span>
          </div>
          <.link
            navigate={~p"/campaigns/#{campaign.slug}"}
            class="text-xs text-primary hover:underline"
          >
            Open timeline →
          </.link>
        </div>
      </div>
    </div>
    """
  end
end
