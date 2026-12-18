defmodule OpsCenterWeb.BuildContainerLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Helpers, only: [mission_name: 2]
  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.Deployment
  alias OpsCenter.Domain.Project
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        if connected?(socket) do
          Broadcaster.subscribe(:deployments)
          # Poll infrastructure health every 30s
          :timer.send_interval(30_000, self(), :check_infra_health)
          send(self(), :check_infra_health)
        end

        projects =
          case SafeRead.read(Project, actor: socket.assigns.current_user) do
            {:ok, rows} -> rows
            _ -> []
          end

        projects_by_id = Map.new(projects, &{&1.id, &1})
        deployments = load_deployments(nil, socket.assigns.current_user)

        active = Enum.filter(deployments, &(&1.status in [:pending, :building, :deploying]))
        history = Enum.filter(deployments, &(&1.status in [:completed, :failed]))

        failed_builds = load_failed_builds(socket.assigns.current_user)
        failed_artifacts = load_failed_artifacts(socket.assigns.current_user)

        {:ok,
         assign(socket,
           page_title: "Fabrication",
           active_builds: active,
           build_history: Enum.take(history, 20),
           failed_builds: failed_builds,
           failed_artifacts: failed_artifacts,
           projects: projects,
           projects_by_id: projects_by_id,
           filter_project_id: nil,
           build_agent_health: :checking,
           host_daemon_health: :checking,
           active_steps: %{}
         )}
    end
  end

  @impl true
  def handle_info(:check_infra_health, socket) do
    # Check health in background tasks to avoid blocking
    self_pid = self()

    Task.start(fn ->
      ba = check_build_agent_health()
      send(self_pid, {:infra_health, :build_agent, ba})
    end)

    Task.start(fn ->
      hd = check_host_daemon_health()
      send(self_pid, {:infra_health, :host_daemon, hd})
    end)

    {:noreply, socket}
  end

  def handle_info({:infra_health, :build_agent, status}, socket) do
    {:noreply, assign(socket, build_agent_health: status)}
  end

  def handle_info({:infra_health, :host_daemon, status}, socket) do
    {:noreply, assign(socket, host_daemon_health: status)}
  end

  def handle_info({:deployments, %{event: :telemetry, deployment_id: dep_id, data: telemetry}}, socket) do
    active_steps = apply_active_step(socket.assigns.active_steps, dep_id, telemetry)
    {:noreply, assign(socket, active_steps: active_steps)}
  end

  def handle_info({:deployments, _payload}, socket) do
    deployments = load_deployments(socket.assigns.filter_project_id, socket.assigns.current_user)
    active = Enum.filter(deployments, &(&1.status in [:pending, :building, :deploying]))
    history = Enum.filter(deployments, &(&1.status in [:completed, :failed]))

    {:noreply,
     assign(socket,
       active_builds: active,
       build_history: Enum.take(history, 20),
       failed_builds: load_failed_builds(socket.assigns.current_user),
       failed_artifacts: load_failed_artifacts(socket.assigns.current_user)
     )}
  end

  @impl true
  def handle_event("filter_project", %{"project_id" => "all"}, socket) do
    deployments = load_deployments(nil, socket.assigns.current_user)
    active = Enum.filter(deployments, &(&1.status in [:pending, :building, :deploying]))
    history = Enum.filter(deployments, &(&1.status in [:completed, :failed]))

    {:noreply,
     assign(socket,
       active_builds: active,
       build_history: Enum.take(history, 20),
       failed_builds: load_failed_builds(socket.assigns.current_user),
       failed_artifacts: load_failed_artifacts(socket.assigns.current_user),
       filter_project_id: nil
     )}
  end

  def handle_event("filter_project", %{"project_id" => project_id}, socket) do
    deployments = load_deployments(project_id, socket.assigns.current_user)
    active = Enum.filter(deployments, &(&1.status in [:pending, :building, :deploying]))
    history = Enum.filter(deployments, &(&1.status in [:completed, :failed]))

    {:noreply,
     assign(socket,
       active_builds: active,
       build_history: Enum.take(history, 20),
       failed_builds: load_failed_builds(socket.assigns.current_user),
       failed_artifacts: load_failed_artifacts(socket.assigns.current_user),
       filter_project_id: project_id
     )}
  end

  defp load_deployments(nil, user) do
    Deployment
    |> Ash.Query.sort(started_at: :desc)
    |> Ash.Query.limit(50)
    |> then(&safe(SafeRead.read(&1, actor: user)))
  end

  defp load_deployments(project_id, user) do
    Deployment
    |> Ash.Query.filter(project_id == ^project_id)
    |> Ash.Query.sort(started_at: :desc)
    |> Ash.Query.limit(50)
    |> then(&safe(SafeRead.read(&1, actor: user)))
  end

  defp load_failed_builds(user) do
    BuildQueue
    |> Ash.Query.filter(status == :failed)
    |> Ash.Query.sort(finished_at: :desc)
    |> Ash.Query.limit(10)
    |> then(&safe(SafeRead.read(&1, actor: user)))
  end

  defp load_failed_artifacts(user) do
    BuildArtifact
    |> Ash.Query.filter(status == :failed)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(10)
    |> then(&safe(SafeRead.read(&1, actor: user)))
  end

  defp safe({:ok, rows}), do: rows
  defp safe(_), do: []

  # Where the build agent actually runs, from its own declared placement rather
  # than a literal. Falls back to the first configured host so a fleet with no
  # build_agent project row still resolves to something live, never to a
  # decommissioned name (B-171: per-server facts are derived, not tabulated).
  defp build_agent_fusebox_node do
    # authz: system lookup of the builder's node name; fleet-operator only page
    case Project.by_slug("build_agent", authorize?: false) do
      {:ok, %{target_servers: [server | _]}} ->
        FirecrackerManager.fusebox_node(server)

      _ ->
        case FirecrackerManager.configured_servers() do
          [first | _] -> FirecrackerManager.fusebox_node(first)
          [] -> nil
        end
    end
  rescue
    _ -> nil
  end

  defp check_build_agent_health do
    # Check build agent via Fusebox RPC — execute a lightweight command
    # on the build VM to verify the agent process is alive.
    #
    # Was hardcoded to "server1", decommissioned 2026-06-17 (B-168). Since then
    # `node in Node.list()` could never be true, so this health check has
    # reported the build agent unreachable regardless of its actual state — a
    # permanently-red indicator nobody could fix by fixing the build agent.
    # Ask the build_agent project where it actually runs (a compute host today).
    node = build_agent_fusebox_node()

    if node in Node.list() do
      case :rpc.call(node, Fusebox.SSH, :exec, ["build-agent", "pgrep -f build_agent"], 10_000) do
        {:ok, %{stdout: stdout}} when stdout != "" -> :online
        _ -> :offline
      end
    else
      :offline
    end
  rescue
    _ -> :offline
  end

  defp check_host_daemon_health do
    host_daemon_url =
      :ops_center
      |> Application.get_env(FirecrackerManager, [])
      |> Keyword.get_lazy(:default_host, &FirecrackerManager.default_host/0)

    case Req.get("http://#{host_daemon_url}:9090/api/v1/ping", receive_timeout: 5_000) do
      {:ok, %Req.Response{status: 200}} -> :online
      _ -> :offline
    end
  rescue
    _ -> :offline
  end

  defp apply_active_step(active_steps, dep_id, %{event: "step_started", phase: phase, step: step}) do
    Map.put(active_steps, dep_id, "#{phase}://#{step}")
  end

  defp apply_active_step(active_steps, dep_id, %{event: "step_completed"}) do
    Map.delete(active_steps, dep_id)
  end

  defp apply_active_step(active_steps, dep_id, %{event: "step_failed", step: step}) do
    Map.put(active_steps, dep_id, "FAILED: #{step}")
  end

  defp apply_active_step(active_steps, _dep_id, _telemetry), do: active_steps

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header title="Fabrication" subtitle="Build infrastructure and pipeline status" />

    <%!-- Infrastructure Status --%>
    <div class="grid grid-cols-1 md:grid-cols-2 gap-4 mb-6">
      <div class="cyber-card p-4">
        <div class="flex items-center justify-between mb-2">
          <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90">
            // Build Agent
          </h3>
          <.infra_status status={@build_agent_health} />
        </div>
        <div class="grid grid-cols-2 gap-x-4 gap-y-1 text-xs font-mono">
          <span class="text-base-content/50 uppercase tracking-wider">Access</span>
          <span class="text-base-content/80">Fusebox RPC (server1)</span>
          <span class="text-base-content/50 uppercase tracking-wider">Location</span>
          <span class="text-base-content/80">Build VM ({FirecrackerManager.build_vm_ip()})</span>
          <span class="text-base-content/50 uppercase tracking-wider">Role</span>
          <span class="text-base-content/80">Builds releases, deploys VMs</span>
        </div>
      </div>

      <div class="cyber-card p-4">
        <div class="flex items-center justify-between mb-2">
          <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90">
            // Host Daemon
          </h3>
          <.infra_status status={@host_daemon_health} />
        </div>
        <div class="grid grid-cols-2 gap-x-4 gap-y-1 text-xs font-mono">
          <span class="text-base-content/50 uppercase tracking-wider">Endpoint</span>
          <span class="text-base-content/80">http://{FirecrackerManager.default_host()}:9090</span>
          <span class="text-base-content/50 uppercase tracking-wider">Location</span>
          <span class="text-base-content/80">Host (bare metal)</span>
          <span class="text-base-content/50 uppercase tracking-wider">Role</span>
          <span class="text-base-content/80">VM lifecycle via Fusebox</span>
        </div>
      </div>
    </div>

    <%!-- Project filter --%>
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

    <%!-- Failure Feed --%>
    <div
      :if={@failed_builds != [] or @failed_artifacts != []}
      class="mb-6"
    >
      <h2 class="font-bold text-sm tracking-wider uppercase text-error/90 mb-3 flex items-center gap-2">
        <span class="inline-block w-2 h-2 rounded-full bg-error animate-pulse" /> // Failure Feed
      </h2>

      <div class="space-y-2">
        <div
          :for={bq <- @failed_builds}
          class="cyber-card p-3 border-l-2 border-error"
        >
          <div class="flex justify-between items-start text-xs font-mono">
            <div>
              <span class="text-error font-bold uppercase tracking-wider">BUILD FAILED</span>
              <span class="text-base-content/40 ml-2">
                {mission_name(bq.project_id, @projects_by_id)} // {bq.source_ref &&
                  String.slice(bq.source_ref, 0, 12)}
              </span>
            </div>
            <span class="text-base-content/30 text-[0.55rem]">
              {(bq.finished_at && Calendar.strftime(bq.finished_at, "%Y-%m-%d %H:%M")) || "---"}
            </span>
          </div>
          <div class="mt-1.5 text-xs font-mono text-error/80 bg-error/5 p-2 rounded overflow-x-auto">
            {bq.error_message || "no error message"}
          </div>
        </div>

        <div
          :for={artifact <- @failed_artifacts}
          class="cyber-card p-3 border-l-2 border-error"
        >
          <div class="flex justify-between items-start text-xs font-mono">
            <div>
              <span class="text-error font-bold uppercase tracking-wider">ARTIFACT FAILED</span>
              <span class="text-base-content/40 ml-2">
                {mission_name(artifact.project_id, @projects_by_id)} // {artifact.artifact_hash &&
                  String.slice(artifact.artifact_hash, 0, 12)}
              </span>
            </div>
            <span class="text-base-content/30 text-[0.55rem]">
              {(artifact.build_finished_at &&
                  Calendar.strftime(artifact.build_finished_at, "%Y-%m-%d %H:%M")) || "---"}
            </span>
          </div>
          <div class="mt-1.5 text-xs font-mono text-error/80 bg-error/5 p-2 rounded overflow-x-auto">
            {artifact.build_log_excerpt || "no error details"}
          </div>
        </div>
      </div>
    </div>

    <%!-- Active Builds --%>
    <h2
      :if={@active_builds != []}
      class="font-bold text-sm tracking-wider uppercase text-primary/90 mb-3"
    >
      // Active Fabrications
    </h2>
    <div :if={@active_builds != []} class="space-y-3 mb-6">
      <div
        :for={d <- @active_builds}
        class="cyber-card p-4 border-l-2 border-warning animate-pulse"
      >
        <div class="flex justify-between items-center">
          <span class="font-mono text-xs text-primary/80">
            Build {d.version}
            <span class="text-base-content/40 ml-2">
              // {mission_name(d.project_id, @projects_by_id)}
            </span>
          </span>
          <.status_badge status={d.status} />
        </div>
        <div class="flex gap-4 mt-1 text-xs font-mono text-base-content/50">
          <span :if={Map.has_key?(@active_steps, d.id)} class="text-info">
            {Map.get(@active_steps, d.id)}
          </span>
          <span :if={!Map.has_key?(@active_steps, d.id)}>
            Phase: {d.status}
          </span>
          <span :if={d.started_at}>
            Started: {Calendar.strftime(d.started_at, "%H:%M:%S")}
          </span>
          <.link navigate={"/deployments/#{d.id}"} class="text-primary hover:underline">
            INSPECT >>
          </.link>
        </div>
      </div>
    </div>

    <%!-- Build History --%>
    <h2 class="font-bold text-sm tracking-wider uppercase text-primary/90 mb-3">
      // Fabrication History
    </h2>
    <div
      :if={@build_history != []}
      class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4"
    >
      <.dossier_card
        :for={d <- @build_history}
        title={"Build #{d.version}"}
        subtitle={mission_name(d.project_id, @projects_by_id)}
        status={d.status}
        navigate={"/deployments/#{d.id}"}
      >
        <:field label="Mission">{mission_name(d.project_id, @projects_by_id)}</:field>
        <:field label="Triggered">{d.triggered_by || "---"}</:field>
        <:field label="Started">
          {(d.started_at && Calendar.strftime(d.started_at, "%Y-%m-%d %H:%M")) || "---"}
        </:field>
        <:field label="Duration">
          {(d.duration_seconds && "#{d.duration_seconds}s") || "---"}
        </:field>
        <:field :if={d.status == :failed and d.error_message} label="Error">
          <span class="text-error">{String.slice(d.error_message, 0, 50)}</span>
        </:field>
      </.dossier_card>
    </div>
    <.empty_state
      :if={@active_builds == [] and @build_history == []}
      message="No fabrications executed // Deploy a mission to initialize"
      icon_name="hero-wrench-screwdriver"
    />
    """
  end

  defp infra_status(assigns) do
    ~H"""
    <div class="flex items-center gap-2">
      <div class={[
        "w-2 h-2 rounded-full",
        @status == :online && "bg-success animate-pulse",
        @status == :offline && "bg-error",
        @status == :checking && "bg-warning animate-pulse"
      ]}>
      </div>
      <span class={[
        "text-xs font-mono uppercase tracking-wider",
        @status == :online && "text-success",
        @status == :offline && "text-error",
        @status == :checking && "text-warning"
      ]}>
        {@status}
      </span>
    </div>
    """
  end
end
