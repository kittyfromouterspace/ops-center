defmodule OpsCenterWeb.DeploymentLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_project_access: 2]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Deployment
  alias OpsCenter.PubSub.Broadcaster

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case SafeRead.get(Deployment, id, actor: socket.assigns.current_user) do
      {:ok, deployment} when not is_nil(deployment) ->
        case require_project_access(socket, deployment.project_id) do
          {:error, socket} ->
            {:ok, socket}

          :ok ->
            if connected?(socket) do
              Broadcaster.subscribe(:deployments, id)
              Broadcaster.subscribe(:fusebox_vm_events)
            end

            # Restore persisted telemetry steps from metadata
            persisted_steps = restore_pipeline_steps(deployment)

            {:ok,
             assign(socket,
               page_title: "Strike Op #{deployment.version}",
               deployment: deployment,
               live_log: [],
               vm_events: [],
               telemetry_steps: [],
               pipeline_steps: persisted_steps
             )}
        end

      _ ->
        {:ok,
         socket
         |> put_flash(:error, "STRIKE OP NOT FOUND IN REGISTRY")
         |> push_navigate(to: ~p"/deployments")}
    end
  end

  @impl true
  def handle_info({:deployments, %{event: :log_output, data: data}}, socket) do
    live_log = socket.assigns.live_log ++ [data]
    {:noreply, assign(socket, live_log: live_log)}
  end

  def handle_info({:deployments, %{event: :status_changed}}, socket) do
    case SafeRead.get(Deployment, socket.assigns.deployment.id, actor: socket.assigns.current_user) do
      {:ok, deployment} when not is_nil(deployment) ->
        {:noreply, assign(socket, deployment: deployment)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:deployments, %{event: :telemetry, data: telemetry}}, socket) do
    {:noreply, apply_telemetry(socket, telemetry)}
  end

  def handle_info({:deployments, _payload}, socket) do
    {:noreply, socket}
  end

  def handle_info({:fusebox_vm_events, %{event: event, vm_name: vm_name, payload: payload}}, socket) do
    # Only track VM events during active deployments
    # B-5396: these are the Deployment statuses of a deployment still under
    # way (it used to test :running, which is not one).
    if socket.assigns.deployment.status in [:pending, :building, :deploying] do
      vm_event = %{
        event: event,
        vm_name: vm_name,
        payload: payload,
        at: DateTime.utc_now()
      }

      {:noreply, assign(socket, vm_events: socket.assigns.vm_events ++ [vm_event])}
    else
      {:noreply, socket}
    end
  end

  # --- Telemetry Restoration ---

  defp restore_pipeline_steps(deployment) do
    raw_steps = get_in(deployment.metadata || %{}, ["telemetry_steps"]) || []

    # Replay persisted telemetry events to rebuild the pipeline_steps list
    Enum.reduce(raw_steps, [], fn event, acc ->
      phase = event["phase"]
      step = event["step"]
      duration_ms = event["duration_ms"]

      case event["event"] do
        "pipeline_started" ->
          new_steps =
            Enum.map(event["steps"] || [], fn name ->
              %{step: name, phase: phase, status: :pending, duration_ms: nil}
            end)

          acc ++ new_steps

        "step_started" ->
          update_or_add(acc, phase, step, :running, nil)

        "step_completed" ->
          update_or_add(acc, phase, step, :completed, duration_ms)

        "step_failed" ->
          update_or_add(acc, phase, step, :failed, duration_ms)

        "phase_transition" ->
          acc ++ [%{step: step, phase: "", status: :phase_transition, duration_ms: nil}]

        _ ->
          acc
      end
    end)
  end

  defp update_or_add(steps, phase, step_name, status, duration_ms) do
    if Enum.any?(steps, &(&1.step == step_name && &1.phase == phase)) do
      Enum.map(steps, fn
        %{step: ^step_name, phase: ^phase} = s ->
          %{s | status: status, duration_ms: duration_ms || s.duration_ms}

        other ->
          other
      end)
    else
      steps ++ [%{step: step_name, phase: phase, status: status, duration_ms: duration_ms}]
    end
  end

  # --- Telemetry Processing ---

  defp apply_telemetry(socket, %{event: "pipeline_started", phase: phase, steps: steps}) when is_list(steps) do
    # Initialize step list from pipeline declaration
    new_steps =
      Enum.map(steps, fn step_name ->
        %{step: step_name, phase: phase, status: :pending, duration_ms: nil}
      end)

    assign(socket, pipeline_steps: socket.assigns.pipeline_steps ++ new_steps)
  end

  defp apply_telemetry(socket, %{event: "step_started", phase: phase, step: step_name}) do
    steps = update_step(socket.assigns.pipeline_steps, phase, step_name, :running, nil)

    # If this is a deploy step not in the pipeline_steps list, add it dynamically
    steps =
      if Enum.any?(steps, &(&1.step == step_name && &1.phase == phase)) do
        steps
      else
        steps ++ [%{step: step_name, phase: phase, status: :running, duration_ms: nil}]
      end

    assign(socket, pipeline_steps: steps)
  end

  defp apply_telemetry(socket, %{event: "step_completed", phase: phase, step: step_name, duration_ms: duration_ms}) do
    steps =
      update_step(socket.assigns.pipeline_steps, phase, step_name, :completed, duration_ms)

    assign(socket, pipeline_steps: steps)
  end

  defp apply_telemetry(socket, %{event: "step_failed", phase: phase, step: step_name} = evt) do
    duration_ms = Map.get(evt, :duration_ms)

    steps =
      update_step(socket.assigns.pipeline_steps, phase, step_name, :failed, duration_ms)

    assign(socket, pipeline_steps: steps)
  end

  defp apply_telemetry(socket, %{event: "phase_transition", step: label}) when is_binary(label) do
    transition = %{step: label, phase: "", status: :phase_transition, duration_ms: nil}
    assign(socket, pipeline_steps: socket.assigns.pipeline_steps ++ [transition])
  end

  defp apply_telemetry(socket, _telemetry), do: socket

  defp update_step(steps, phase, step_name, status, duration_ms) do
    found = Enum.any?(steps, &(&1.step == step_name && &1.phase == phase))

    if found do
      Enum.map(steps, fn
        %{step: ^step_name, phase: ^phase} = s ->
          %{s | status: status, duration_ms: duration_ms || s.duration_ms}

        other ->
          other
      end)
    else
      steps ++ [%{step: step_name, phase: phase, status: status, duration_ms: duration_ms}]
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={"Strike Op #{@deployment.version}"}
      subtitle={"Triggered by #{@deployment.triggered_by || "UNKNOWN"}"}
    >
      <:actions>
        <.status_badge status={@deployment.status} class="badge-lg" />
      </:actions>
    </.page_header>

    <div class="mb-6">
      <.deployment_progress deployment={@deployment} />
    </div>

    <div :if={@pipeline_steps != []} class="mb-6">
      <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90 mb-3">
        // Pipeline Progress
      </h3>
      <.step_tracker steps={@pipeline_steps} />
    </div>

    <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
      <.dossier_card title="Operation Details" subtitle="strike op configuration">
        <:field label="Version">{@deployment.version}</:field>
        <:field label="Status">{@deployment.status}</:field>
        <:field label="Strategy">{@deployment.strategy}</:field>
        <:field label="Error">{@deployment.error_message || "---"}</:field>
      </.dossier_card>

      <.dossier_card title="Timeline" subtitle="execution window">
        <:field label="Started">
          {(@deployment.started_at && Calendar.strftime(@deployment.started_at, "%Y-%m-%d %H:%M")) ||
            "---"}
        </:field>
        <:field label="Completed">
          {(@deployment.completed_at && Calendar.strftime(@deployment.completed_at, "%Y-%m-%d %H:%M")) ||
            "---"}
        </:field>
        <:field label="Duration">
          {(@deployment.duration_seconds && "#{@deployment.duration_seconds}s") || "---"}
        </:field>
      </.dossier_card>
    </div>

    <div :if={@vm_events != []} id="vm-events" class="mt-6">
      <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90 mb-3">
        // VM State Transitions
      </h3>
      <div class="bg-base-300 rounded p-4 font-mono text-xs max-h-48 overflow-y-auto">
        <div :for={evt <- @vm_events} class="whitespace-pre-wrap text-primary/80">
          [{Calendar.strftime(evt.at, "%H:%M:%S")}] {evt.vm_name}: {evt.event} {inspect(evt.payload)}
        </div>
      </div>
    </div>

    <div :if={@live_log != []} class="mt-6">
      <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90 mb-3">
        // Live Output
      </h3>
      <.log_viewer id="live-log" log={Enum.join(@live_log)} />
    </div>

    <div :if={@deployment.log && @live_log == []} class="mt-6">
      <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90 mb-3">
        // Strike Op Log
      </h3>
      <.log_viewer id="deployment-log" log={@deployment.log} />
    </div>
    """
  end
end
