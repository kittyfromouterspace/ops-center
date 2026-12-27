defmodule OpsCenterWeb.ActivityLive do
  @moduledoc """
  Activity, at `/activity` (B-5404): what the platform did, moved off
  Mission Control so the landing page only says whether anything needs you.
  Tabs, `?tab=`:

  - Changes (default): deploys, builds, config, secret and variable writes
    in the last 24 hours.
  - Automation: alert claims, builds and swaps in progress, proposal
    outcomes over 7 days.
  - Traffic: fleet edge traffic; each tile opens the mission's traffic.

  Fleet operators only (B-5398).
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.BoardComponents, only: [automation: 1, changes: 1]
  import OpsCenterWeb.TrafficComponents, only: [fleet_traffic: 1]

  alias OpsCenter.MissionControl.Board
  alias OpsCenter.PubSub.Broadcaster

  on_mount {OpsCenterWeb.LiveUserAuth, {:require, :fleet}}

  @tabs [changes: "Changes", automation: "Automation", traffic: "Traffic"]
  @refresh_ms 60_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Broadcaster.subscribe(:traffic)
      Process.send_after(self(), :refresh, @refresh_ms)
    end

    {:ok, assign(socket, page_title: OpsCenterWeb.Nav.title(:activity), tab: :changes, tabs: @tabs)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, socket |> assign(:tab, tab_param(params, @tabs)) |> load()}
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, load(socket)}
  end

  def handle_info({:traffic, _payload}, %{assigns: %{tab: :traffic}} = socket), do: {:noreply, load(socket)}

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp load(%{assigns: %{tab: :traffic}} = socket) do
    projects =
      case OpsCenter.Ash.SafeRead.read(OpsCenter.Domain.Project,
             actor: socket.assigns.current_user
           ) do
        {:ok, projects} -> projects
        _ -> []
      end

    assign(socket,
      traffic: OpsCenter.Traffic.fleet_overview(),
      traffic_names: Map.new(projects, &{&1.slug, &1.name})
    )
  end

  defp load(socket) do
    board = Board.assemble(Board.load(socket.assigns.current_user))
    assign(socket, automation: board.automation, changes: board.changes)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:activity)}
      subtitle="What changed, what the automation is doing, and edge traffic."
    />

    <.page_tabs path="/activity" tabs={@tabs} active={@tab} />

    <.changes :if={@tab == :changes} changes={@changes} />
    <.automation :if={@tab == :automation} automation={@automation} />
    <.fleet_traffic :if={@tab == :traffic} overview={@traffic} names={@traffic_names} />
    """
  end
end
