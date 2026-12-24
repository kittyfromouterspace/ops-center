defmodule OpsCenterWeb.MissionLive.ProcessesComponent do
  @moduledoc """
  B-46: the PROCESSES tab of the project page.

  Everyone who can open the project sees its declared background processes
  and their latest state per server. Admins also restart, pause and resume
  them. Every write goes through `OpsCenter.Domain.ProcessControl` with the
  signed-in user as the actor, so the UI is held to the same admin policy and
  leaves the same `OperatorAction` rows as the MCP tools. Process output is
  never collected, so there is none to show.
  """

  use OpsCenterWeb, :live_component

  alias OpsCenter.Domain.BackgroundProcess
  alias OpsCenter.Domain.BackgroundProcessState
  alias OpsCenter.Domain.ProcessControl

  @impl true
  def mount(socket), do: {:ok, assign(socket, message: nil)}

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    {:ok, assign(socket, :rows, load_rows(socket.assigns.project))}
  end

  @impl true
  def handle_event(event, %{"name" => name}, socket)
      when event in ["process_restart", "process_pause", "process_resume"] do
    action =
      %{
        "process_restart" => :restart_process,
        "process_pause" => :pause_process,
        "process_resume" => :resume_process
      }[event]

    message =
      ProcessControl
      |> Ash.ActionInput.for_action(
        action,
        %{project: socket.assigns.project.slug, process: name},
        actor: socket.assigns.current_user,
        authorize?: true
      )
      |> Ash.run_action()
      |> case do
        {:ok, msg} ->
          {:info, msg}

        {:error, %Ash.Error.Forbidden{}} ->
          {:error, "Only admins can change background processes."}

        {:error, err} ->
          {:error, Exception.message(err)}
      end

    {:noreply, assign(socket, message: message, rows: load_rows(socket.assigns.project))}
  end

  defp load_rows(project) do
    # authz: project access checked in MissionLive.mount; this project's process states only
    states =
      project.id
      |> BackgroundProcessState.for_project!(authorize?: false)
      |> Enum.group_by(& &1.process_name)

    # authz: project access checked in MissionLive.mount; this project's declarations only
    project.id
    |> BackgroundProcess.for_project!(authorize?: false)
    |> Enum.map(&%{process: &1, states: Map.get(states, &1.name, [])})
  rescue
    _ -> []
  end

  defp state_class(%{flapping: true}), do: "badge-error"
  defp state_class(%{supervisor: :up, running: r, desired: d}) when r >= d, do: "badge-success"
  defp state_class(_), do: "badge-warning"

  @impl true
  def render(assigns) do
    ~H"""
    <div id="mission-processes">
      <p class="text-sm text-base-content/60 tracking-wider mb-4">
        Background processes the guest supervisor runs in this mission's replicas (queue workers,
        websocket servers). Process output is never collected; read the app's own logs.
      </p>

      <div
        :if={@message}
        class={"alert alert-sm mb-4 " <> if(elem(@message, 0) == :error, do: "alert-error", else: "alert-info")}
      >
        {elem(@message, 1)}
      </div>

      <div :if={@rows == []} class="cyber-card p-4 text-sm text-base-content/60">
        No background processes. Declare one over MCP with <span class="font-mono">set_process</span>.
      </div>

      <div :if={@rows != []} class="cyber-card overflow-x-auto">
        <table class="table table-sm">
          <thead>
            <tr>
              <th class="uppercase text-xs tracking-wider">Name</th>
              <th class="uppercase text-xs tracking-wider">Command</th>
              <th class="uppercase text-xs tracking-wider">Where</th>
              <th class="uppercase text-xs tracking-wider">State per server</th>
              <th :if={@admin?}></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @rows}>
              <td class="font-mono text-xs">{row.process.name}</td>
              <td class="font-mono text-xs break-all">{Enum.join(row.process.argv, " ")}</td>
              <td class="text-xs">
                {row.process.processes}x {if row.process.replicas == :one,
                  do: "on one replica (#{row.process.assigned_server || "unplaced"})",
                  else: "per replica"}
                <span :if={row.process.paused} class="badge badge-sm">PAUSED</span>
              </td>
              <td class="text-xs space-y-1">
                <div :for={s <- row.states}>
                  <span class={"badge badge-sm " <> state_class(s)}>{s.running}/{s.desired}</span>
                  <span class="font-mono">{s.server_name}</span>
                  <span class="text-base-content/50">
                    supervisor {s.supervisor} · restarts {s.restarts} · failed {s.failed}
                  </span>
                  <span :if={s.flapping} class="badge badge-sm badge-error">FLAPPING</span>
                  <span :if={s.error} class="text-error">{s.error}</span>
                </div>
                <span :if={row.states == []} class="text-base-content/40">no state yet</span>
              </td>
              <td :if={@admin?} class="whitespace-nowrap">
                <button
                  class="btn btn-xs"
                  phx-click="process_restart"
                  phx-target={@myself}
                  phx-value-name={row.process.name}
                  data-confirm={"Restart #{row.process.name} gracefully on every replica?"}
                >
                  Restart
                </button>
                <button
                  :if={!row.process.paused}
                  class="btn btn-xs"
                  phx-click="process_pause"
                  phx-target={@myself}
                  phx-value-name={row.process.name}
                  data-confirm={"Stop #{row.process.name} on every replica until resumed?"}
                >
                  Pause
                </button>
                <button
                  :if={row.process.paused}
                  class="btn btn-xs"
                  phx-click="process_resume"
                  phx-target={@myself}
                  phx-value-name={row.process.name}
                >
                  Resume
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end
end
