defmodule OpsCenterWeb.DeploymentsLive do
  @moduledoc """
  Deployments, with two tabs (B-5397): History (this module) and Builds
  (`DeploymentsLive.BuildsTab`, was `/build`; fleet operators only). The tab
  is `?tab=`.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Helpers, only: [mission_name: 2]
  import OpsCenterWeb.Live.AuthHelpers, only: [filter_projects: 2, filter_deployments: 2]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Deployment
  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenterWeb.DeploymentsLive.BuildsTab

  require Ash.Query

  # B-5398: same rule as the sidebar entry.
  on_mount {OpsCenterWeb.LiveUserAuth, {:require, :staff}}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Broadcaster.subscribe(:deployments)
    end

    projects =
      OpsCenter.Domain.Project
      |> then(&safe(SafeRead.read(&1, actor: socket.assigns.current_user)))
      |> filter_projects(socket)

    projects_by_id = Map.new(projects, &{&1.id, &1})

    deployments =
      Deployment
      |> then(&safe(SafeRead.read(&1, actor: socket.assigns.current_user)))
      |> filter_deployments(socket)

    {:ok,
     assign(socket,
       page_title: OpsCenterWeb.Nav.title(:deployments),
       deployments: deployments,
       projects: projects,
       projects_by_id: projects_by_id,
       filter_project_id: nil,
       tabs: tabs_for(socket.assigns.current_user),
       tab: :history
     )}
  end

  # The Builds tab shows fleet infrastructure: fleet operators only, like the
  # /build page it replaces.
  defp tabs_for(user) do
    if OpsCenter.Access.fleet_operator?(user),
      do: [history: "History", builds: "Builds"],
      else: [history: "History"]
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = tab_param(params, socket.assigns.tabs)
    socket = assign(socket, :tab, tab)
    {:noreply, if(tab == :builds, do: BuildsTab.load(socket), else: socket)}
  end

  @impl true
  def handle_info(msg, %{assigns: %{tab: :builds}} = socket) do
    case BuildsTab.handle_info(msg, socket) do
      {:ok, socket} -> {:noreply, socket}
      :skip -> {:noreply, socket}
    end
  end

  def handle_info({:deployments, _payload}, socket) do
    deployments =
      socket.assigns.filter_project_id
      |> load_deployments(socket.assigns.current_user)
      |> filter_deployments(socket)

    {:noreply, assign(socket, deployments: deployments)}
  end

  # Leftovers of the Builds tab (a health-check tick) after switching away;
  # dropping the tick ends its 30 s chain.
  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_event("filter_project", %{"project_id" => "all"}, socket) do
    deployments =
      nil
      |> load_deployments(socket.assigns.current_user)
      |> filter_deployments(socket)

    {:noreply, assign(socket, deployments: deployments, filter_project_id: nil)}
  end

  def handle_event("filter_project", %{"project_id" => project_id}, socket) do
    deployments =
      project_id
      |> load_deployments(socket.assigns.current_user)
      |> filter_deployments(socket)

    {:noreply, assign(socket, deployments: deployments, filter_project_id: project_id)}
  end

  defp load_deployments(nil, user) do
    Deployment
    |> Ash.Query.sort(started_at: :desc)
    |> then(&safe(SafeRead.read(&1, actor: user)))
  end

  defp load_deployments(project_id, user) do
    Deployment
    |> Ash.Query.filter(project_id == ^project_id)
    |> Ash.Query.sort(started_at: :desc)
    |> then(&safe(SafeRead.read(&1, actor: user)))
  end

  defp safe({:ok, rows}), do: rows
  defp safe(_), do: []

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:deployments)}
      subtitle={
        if can?(@current_user, :fleet),
          do: "Every deployment of every mission, newest first.",
          else: "Deployments of your missions, newest first."
      }
    />

    <.page_tabs :if={length(@tabs) > 1} path="/deployments" tabs={@tabs} active={@tab} />

    <BuildsTab.tab
      :if={@tab == :builds}
      queue={@queue}
      active_builds={@active_builds}
      failed_builds={@failed_builds}
      failed_artifacts={@failed_artifacts}
      build_agent_health={@build_agent_health}
      host_daemon_health={@host_daemon_health}
      active_steps={@active_steps}
      projects_by_id={@projects_by_id}
    />

    <div :if={@tab == :history}>
      <div class="flex gap-2 mb-6 flex-wrap">
        <button
          class={[
            "btn btn-sm uppercase tracking-wider",
            (is_nil(@filter_project_id) && "btn-primary") || "btn-ghost"
          ]}
          phx-click="filter_project"
          phx-value-project_id="all"
        >
          ALL MISSIONS
        </button>
        <button
          :for={project <- @projects}
          class={[
            "btn btn-sm uppercase tracking-wider",
            (@filter_project_id == project.id && "btn-primary") || "btn-ghost"
          ]}
          phx-click="filter_project"
          phx-value-project_id={project.id}
        >
          {project.name}
        </button>
      </div>

      <div :if={@deployments != []} class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
        <.dossier_card
          :for={d <- @deployments}
          title={d.version}
          subtitle={mission_name(d.project_id, @projects_by_id)}
          status={d.status}
          navigate={"/deployments/#{d.id}"}
        >
          <:field label="Mission">{mission_name(d.project_id, @projects_by_id)}</:field>
          <:field label="Strategy">{d.strategy}</:field>
          <:field label="Started">
            {(d.started_at && Calendar.strftime(d.started_at, "%Y-%m-%d %H:%M")) || "---"}
          </:field>
          <:field label="Duration">
            {(d.duration_seconds && "#{d.duration_seconds}s") || "---"}
          </:field>
        </.dossier_card>
      </div>
      <div :if={@deployments == []} id="deployments-empty">
        <.empty_state message="No deployments yet." icon_name="hero-rocket-launch">
          <:action>
            A deployment starts when a mission's repository gets a push, or from the mission's page.
            <.link navigate={~p"/missions"} class="link link-primary">Go to Missions</.link>
          </:action>
        </.empty_state>
      </div>
    </div>
    """
  end
end
