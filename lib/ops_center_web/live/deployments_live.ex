defmodule OpsCenterWeb.DeploymentsLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Helpers, only: [mission_name: 2]
  import OpsCenterWeb.Live.AuthHelpers, only: [filter_projects: 2, filter_deployments: 2]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Deployment
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query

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
       page_title: "Strike Ops",
       deployments: deployments,
       projects: projects,
       projects_by_id: projects_by_id,
       filter_project_id: nil
     )}
  end

  @impl true
  def handle_info({:deployments, _payload}, socket) do
    deployments =
      socket.assigns.filter_project_id
      |> load_deployments(socket.assigns.current_user)
      |> filter_deployments(socket)

    {:noreply, assign(socket, deployments: deployments)}
  end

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
    <.page_header title="Strike Ops" subtitle="Deployment history and operational status" />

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
        title={"Release #{d.version}"}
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
    <.empty_state
      :if={@deployments == []}
      message="No strike ops executed // Deploy to initialize"
      icon_name="hero-rocket-launch"
    />
    """
  end
end
