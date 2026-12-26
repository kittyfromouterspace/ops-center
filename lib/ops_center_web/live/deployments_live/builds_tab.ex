defmodule OpsCenterWeb.DeploymentsLive.BuildsTab do
  @moduledoc """
  The Builds tab of Deployments (B-5397; was `/build`, BuildContainerLive):
  build agent and host daemon health, the build queue, builds in progress
  with their live step, and the recent build failures. Deployment history
  is the History tab; it is not repeated here.

  Fleet operators only: `DeploymentsLive` shows the tab only to them.
  """
  use OpsCenterWeb, :html

  import OpsCenterWeb.Helpers, only: [mission_name: 2]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.Deployment
  alias OpsCenter.Domain.Project
  alias OpsCenter.Infrastructure.FirecrackerManager

  require Ash.Query

  @health_every_ms 30_000

  @doc "Assigns the tab's data and starts a health check."
  def load(socket) do
    user = socket.assigns.current_user
    if Phoenix.LiveView.connected?(socket), do: send(self(), :check_infra_health)

    socket
    |> assign(
      :queue,
      BuildQueue
      |> Ash.Query.filter(status in [:queued, :building])
      |> Ash.Query.sort(inserted_at: :asc)
      |> read(user)
    )
    |> assign(
      :active_builds,
      Deployment
      |> Ash.Query.filter(status in [:pending, :building, :deploying])
      |> Ash.Query.sort(started_at: :desc)
      |> read(user)
    )
    |> assign(
      :failed_builds,
      BuildQueue
      |> Ash.Query.filter(status == :failed)
      |> Ash.Query.sort(finished_at: :desc)
      |> Ash.Query.limit(10)
      |> read(user)
    )
    |> assign(
      :failed_artifacts,
      BuildArtifact
      |> Ash.Query.filter(status == :failed)
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(10)
      |> read(user)
    )
    |> assign_new(:build_agent_health, fn -> :checking end)
    |> assign_new(:host_daemon_health, fn -> :checking end)
    |> assign_new(:active_steps, fn -> %{} end)
  end

  defp read(query, user) do
    case SafeRead.read(query, actor: user) do
      {:ok, rows} -> rows
      _ -> []
    end
  end

  @doc """
  The tab's messages. Returns `{:ok, socket}` when it handled one, `:skip`
  otherwise.
  """
  def handle_info(:check_infra_health, socket) do
    pid = self()
    Task.start(fn -> send(pid, {:infra_health, :build_agent, check_build_agent_health()}) end)
    Task.start(fn -> send(pid, {:infra_health, :host_daemon, check_host_daemon_health()}) end)
    Process.send_after(pid, :check_infra_health, @health_every_ms)
    {:ok, socket}
  end

  def handle_info({:infra_health, :build_agent, status}, socket), do: {:ok, assign(socket, :build_agent_health, status)}

  def handle_info({:infra_health, :host_daemon, status}, socket), do: {:ok, assign(socket, :host_daemon_health, status)}

  def handle_info({:deployments, %{event: :telemetry, deployment_id: id, data: telemetry}}, socket),
    do: {:ok, assign(socket, :active_steps, apply_active_step(socket.assigns.active_steps, id, telemetry))}

  def handle_info({:deployments, _payload}, socket), do: {:ok, load(socket)}

  def handle_info(_msg, _socket), do: :skip

  # Where the build agent runs, from its own placement (B-171).
  defp build_agent_fusebox_node do
    # authz: system lookup of the builder's node name; fleet-operator only tab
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

  # Asks Fusebox on the build agent's host whether the agent process runs
  # (B-168: it used to ask a decommissioned host and was always red).
  defp check_build_agent_health do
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
    host =
      :ops_center
      |> Application.get_env(FirecrackerManager, [])
      |> Keyword.get_lazy(:default_host, &FirecrackerManager.default_host/0)

    case Req.get("http://#{host}:9090/api/v1/ping", receive_timeout: 5_000) do
      {:ok, %Req.Response{status: 200}} -> :online
      _ -> :offline
    end
  rescue
    _ -> :offline
  end

  defp apply_active_step(steps, id, %{event: "step_started", phase: phase, step: step}),
    do: Map.put(steps, id, "#{phase}: #{step}")

  defp apply_active_step(steps, id, %{event: "step_completed"}), do: Map.delete(steps, id)

  defp apply_active_step(steps, id, %{event: "step_failed", step: step}), do: Map.put(steps, id, "Failed: #{step}")

  defp apply_active_step(steps, _id, _telemetry), do: steps

  defp short(nil), do: "—"
  defp short(s), do: String.slice(s, 0, 12)

  attr :queue, :list, required: true
  attr :active_builds, :list, required: true
  attr :failed_builds, :list, required: true
  attr :failed_artifacts, :list, required: true
  attr :build_agent_health, :atom, required: true
  attr :host_daemon_health, :atom, required: true
  attr :active_steps, :map, required: true
  attr :projects_by_id, :map, required: true

  def tab(assigns) do
    ~H"""
    <div class="grid grid-cols-1 md:grid-cols-2 gap-4 mb-6">
      <div id="build-agent-health" class="cyber-card p-4">
        <div class="flex items-center justify-between mb-2">
          <h3 class="font-bold text-sm text-primary/90">Build agent</h3>
          <.health status={@build_agent_health} />
        </div>
        <dl class="grid grid-cols-2 gap-x-4 gap-y-1 text-xs font-mono">
          <dt class="text-base-content/70">Location</dt>
          <dd>Build VM ({FirecrackerManager.build_vm_ip()})</dd>
          <dt class="text-base-content/70">Role</dt>
          <dd>Builds releases</dd>
        </dl>
      </div>

      <div id="host-daemon-health" class="cyber-card p-4">
        <div class="flex items-center justify-between mb-2">
          <h3 class="font-bold text-sm text-primary/90">Host daemon</h3>
          <.health status={@host_daemon_health} />
        </div>
        <dl class="grid grid-cols-2 gap-x-4 gap-y-1 text-xs font-mono">
          <dt class="text-base-content/70">Endpoint</dt>
          <dd>http://{FirecrackerManager.default_host()}:9090</dd>
          <dt class="text-base-content/70">Role</dt>
          <dd>VM lifecycle through Fusebox</dd>
        </dl>
      </div>
    </div>

    <section id="build-queue" class="mb-6">
      <h2 class="font-bold text-sm text-primary/90 mb-3">Build queue</h2>
      <div :if={@queue != []} class="cyber-card overflow-x-auto">
        <.table id="build-queue-table" rows={@queue}>
          <:col :let={b} label="Mission">{mission_name(b.project_id, @projects_by_id)}</:col>
          <:col :let={b} label="Commit"><span class="font-mono">{short(b.source_ref)}</span></:col>
          <:col :let={b} label="Status"><.status_badge status={b.status} /></:col>
          <:col :let={b} label="Step">{b.current_step || "—"}</:col>
          <:col :let={b} label="Builder">{b.claimed_by || "—"}</:col>
        </.table>
      </div>
      <p :if={@queue == []} class="text-sm text-base-content/70">Nothing is queued.</p>
    </section>

    <section :if={@active_builds != []} id="active-builds" class="mb-6">
      <h2 class="font-bold text-sm text-primary/90 mb-3">In progress</h2>
      <div class="space-y-3">
        <div :for={d <- @active_builds} class="cyber-card p-4 border-l-2 border-warning">
          <div class="flex justify-between items-center">
            <span class="font-mono text-sm">
              {d.version}
              <span class="text-base-content/70 ml-2">{mission_name(d.project_id, @projects_by_id)}</span>
            </span>
            <.status_badge status={d.status} />
          </div>
          <div class="flex flex-wrap gap-4 mt-1 text-xs font-mono text-base-content/70">
            <span class="text-info">{Map.get(@active_steps, d.id, "Phase: #{d.status}")}</span>
            <span :if={d.started_at}>Started <.time at={d.started_at} /></span>
            <.link navigate={"/deployments/#{d.id}"} class="link link-primary">Open</.link>
          </div>
        </div>
      </div>
    </section>

    <section :if={@failed_builds != [] or @failed_artifacts != []} id="build-failures">
      <h2 class="font-bold text-sm text-error mb-3">Recent failures</h2>
      <div class="space-y-2">
        <div :for={bq <- @failed_builds} class="cyber-card p-3 border-l-2 border-error">
          <div class="flex justify-between items-start text-xs font-mono">
            <span>
              <span class="text-error font-bold">Build failed</span>
              <span class="text-base-content/70 ml-2">
                {mission_name(bq.project_id, @projects_by_id)}, {short(bq.source_ref)}
              </span>
            </span>
            <.time at={bq.finished_at} class="text-base-content/70" />
          </div>
          <div class="mt-1.5 text-xs font-mono text-error bg-error/5 p-2 rounded overflow-x-auto">
            {bq.error_message || "No error message."}
          </div>
        </div>
        <div :for={a <- @failed_artifacts} class="cyber-card p-3 border-l-2 border-error">
          <div class="flex justify-between items-start text-xs font-mono">
            <span>
              <span class="text-error font-bold">Build failed</span>
              <span class="text-base-content/70 ml-2">
                {mission_name(a.project_id, @projects_by_id)}, build hash {short(a.artifact_hash)}
              </span>
            </span>
            <.time at={a.build_finished_at} class="text-base-content/70" />
          </div>
          <div class="mt-1.5 text-xs font-mono text-error bg-error/5 p-2 rounded overflow-x-auto">
            {a.build_log_excerpt || "No error details."}
          </div>
        </div>
      </div>
    </section>
    """
  end

  attr :status, :atom, required: true

  defp health(assigns) do
    ~H"""
    <.status_badge
      status={(@status == :checking && :pending) || @status}
      label={%{online: "Online", offline: "Offline", checking: "Checking…"}[@status]}
    />
    """
  end
end
