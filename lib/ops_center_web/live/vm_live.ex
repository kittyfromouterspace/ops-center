defmodule OpsCenterWeb.VmLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Vm
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenterWeb.ErrorMessage

  require Ash.Query

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        case SafeRead.get(Vm, id, actor: socket.assigns.current_user) do
          {:ok, vm} when not is_nil(vm) ->
            if connected?(socket) do
              Broadcaster.subscribe(:metrics, id)
              Broadcaster.subscribe(:vms, id)
              Broadcaster.subscribe(:fusebox_vm_events, vm.name)
            end

            vm_metrics = load_vm_metrics(id, socket.assigns.current_user)

            {:ok,
             assign(socket,
               page_title: vm.name,
               vm: vm,
               # B-5398: Start/Stop/Restart only for who may run them (an
               # admin or a managing member of the VM's mission).
               may_manage: Vm.can_restart_vm?(socket.assigns.current_user, vm.id),
               vm_metrics: vm_metrics,
               active_tab: :overview,
               console_lines: [],
               console_streaming: false
             )}

          _ ->
            {:ok,
             socket
             |> put_flash(:error, "CONTAINER NOT FOUND IN REGISTRY")
             |> push_navigate(to: "/servers?tab=vms")}
        end
    end
  end

  @impl true
  def handle_info({:metrics, _payload}, socket) do
    vm_metrics = load_vm_metrics(socket.assigns.vm.id, socket.assigns.current_user)
    {:noreply, assign(socket, vm_metrics: vm_metrics)}
  end

  def handle_info({:vms, _payload}, socket) do
    case SafeRead.get(Vm, socket.assigns.vm.id, actor: socket.assigns.current_user) do
      {:ok, vm} when not is_nil(vm) -> {:noreply, assign(socket, vm: vm)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:fusebox_vm_events, %{event: event, vm_name: _vm_name, payload: payload}}, socket) do
    # Refresh VM from database on state-changing events
    socket =
      case event do
        e when e in [:started, :stopped, :crashed, :state_changed] ->
          case SafeRead.get(Vm, socket.assigns.vm.id, actor: socket.assigns.current_user) do
            {:ok, vm} when not is_nil(vm) -> assign(socket, vm: vm)
            _ -> socket
          end

        _ ->
          socket
      end

    # Append event to console if streaming
    socket =
      if socket.assigns.console_streaming do
        line = "[#{event}] #{inspect(payload)}"
        assign(socket, console_lines: socket.assigns.console_lines ++ [line])
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:vm_log, _vm_name, line}, socket) do
    if socket.assigns.console_streaming do
      {:noreply, assign(socket, console_lines: socket.assigns.console_lines ++ [line])}
    else
      {:noreply, socket}
    end
  end

  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, active_tab: String.to_existing_atom(tab))}
  end

  def handle_event("start_vm", _params, socket) do
    vm_action(socket, &Vm.start_vm/2, "is starting", "was not started")
  end

  def handle_event("stop_vm", _params, socket) do
    vm_action(socket, &Vm.stop_vm/2, "is stopping", "was not stopped")
  end

  def handle_event("start_console", _params, socket) do
    # Streaming a VM's console is the :logs action: same policy (admin or a
    # managing project member), so a read-only viewer cannot open it.
    if Vm.can_logs?(socket.assigns.current_user, socket.assigns.vm.id) do
      start_console(socket)
    else
      {:noreply, put_flash(socket, :error, "Not authorized to stream this VM's console")}
    end
  end

  def handle_event("stop_console", _params, socket) do
    {:noreply, assign(socket, console_streaming: false)}
  end

  def handle_event("clear_console", _params, socket) do
    {:noreply, assign(socket, console_lines: [])}
  end

  def handle_event("restart_vm", _params, socket) do
    vm_action(socket, &Vm.restart_vm/2, "is restarting", "was not restarted")
  end

  # B-5399: a failure (an unreachable host, a VM without a server) is a
  # sentence in a flash, never an inspected term or a crashed page.
  defp vm_action(socket, action, done, failed) do
    vm = socket.assigns.vm
    actor = socket.assigns.current_user

    case ErrorMessage.attempt(fn -> action.(vm.id, actor: actor) end) do
      {:ok, _} ->
        {:noreply, socket |> reload_vm() |> put_flash(:info, "#{vm.name} #{done}.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, ErrorMessage.message(reason, "#{vm.name} #{failed}"))}
    end
  end

  defp reload_vm(socket) do
    case SafeRead.get(Vm, socket.assigns.vm.id, actor: socket.assigns.current_user) do
      {:ok, vm} when not is_nil(vm) -> assign(socket, vm: vm)
      _ -> socket
    end
  end

  defp start_console(socket) do
    vm = socket.assigns.vm

    # Start log streaming via RPC to Fusebox node
    server =
      vm.server_id &&
        case SafeRead.get(OpsCenter.Domain.Server, vm.server_id, actor: socket.assigns.current_user) do
          {:ok, srv} when not is_nil(srv) -> srv
          _ -> nil
        end

    host =
      (server && server.ip_address) || FirecrackerManager.default_host()

    node = FirecrackerManager.fusebox_node_for_host(host)
    FirecrackerManager.ensure_connected(node)
    subscriber = self()

    # Spawn a task that streams logs from Fusebox and forwards to this LiveView
    Task.start(fn ->
      case :rpc.call(node, Fusebox.VM, :stream_logs, [vm.name, subscriber], 10_000) do
        {:badrpc, reason} ->
          send(
            subscriber,
            {:vm_log, vm.name, "[error] Failed to start log stream: #{inspect(reason)}"}
          )

        _ ->
          :ok
      end
    end)

    {:noreply, assign(socket, console_streaming: true)}
  end

  defp load_vm_metrics(vm_id, user) do
    case OpsCenter.Domain.Metric
         |> Ash.Query.filter(vm_id == ^vm_id)
         |> Ash.Query.sort(recorded_at: :desc)
         |> Ash.Query.limit(60)
         |> SafeRead.read(actor: user) do
      {:ok, metrics} -> metrics
      _ -> []
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header title={@vm.name} subtitle={"#{@vm.vm_id} // #{@vm.guest_ip || "NO IP ASSIGNED"}"}>
      <:actions>
        <.status_badge status={@vm.status} class="badge-lg" />
        <%!-- B-5399: only the actions that fit the status, and each asks first. --%>
        <.button
          :if={@may_manage and @vm.status in [:stopped, :error]}
          id="vm-start"
          variant="primary"
          size="sm"
          phx-click="start_vm"
          confirm={"Start #{@vm.name}?"}
        >
          Start
        </.button>
        <.button
          :if={@may_manage and @vm.status in [:running, :starting]}
          id="vm-stop"
          variant="danger"
          size="sm"
          phx-click="stop_vm"
          confirm={"Stop #{@vm.name}? What runs on it goes offline until the VM is started again."}
        >
          Stop
        </.button>
        <.button
          :if={@may_manage and @vm.status in [:running, :error]}
          id="vm-restart"
          variant="secondary"
          size="sm"
          phx-click="restart_vm"
          confirm={"Restart #{@vm.name}? What runs on it is briefly offline."}
        >
          Restart
        </.button>
      </:actions>
    </.page_header>

    <.tab_nav
      tabs={[
        {"OVERVIEW", :overview},
        {"CONSOLE", :console},
        {"TELEMETRY", :metrics},
        {"DIAGNOSTICS", :diagnostics}
      ]}
      active_tab={@active_tab}
    />

    <div :if={@active_tab == :overview}>
      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <.dossier_card title="Container Identity" subtitle="instance configuration">
          <:field label="Service ID">{@vm.vm_id}</:field>
          <:field label="Service">{@vm.image_path || "---"}</:field>
          <:field label="Address">{@vm.guest_ip || "---"}</:field>
        </.dossier_card>

        <.dossier_card
          :if={@vm.memory_mb || @vm.cpu_units}
          title="Resources"
          subtitle="allocated compute"
        >
          <:field label="Memory">{@vm.memory_mb || "---"} MB</:field>
          <:field label="CPU Units">{@vm.cpu_units || "---"}</:field>
          <:field label="PID">{@vm.pid || "---"}</:field>
        </.dossier_card>
      </div>
    </div>

    <div :if={@active_tab == :console}>
      <div class="flex gap-2 mb-4">
        <button
          :if={!@console_streaming}
          class="btn btn-sm btn-success tracking-wider"
          phx-click="start_console"
        >
          START STREAM
        </button>
        <button
          :if={@console_streaming}
          class="btn btn-sm btn-error tracking-wider"
          phx-click="stop_console"
        >
          STOP STREAM
        </button>
        <button class="btn btn-sm btn-ghost tracking-wider" phx-click="clear_console">
          CLEAR
        </button>
      </div>
      <div
        :if={@console_lines != []}
        class="bg-base-300 rounded p-4 font-mono text-xs max-h-96 overflow-y-auto"
      >
        <div :for={line <- @console_lines} class="whitespace-pre-wrap text-primary/80">
          {line}
        </div>
      </div>
      <.empty_state
        :if={@console_lines == []}
        message={
          if @console_streaming,
            do: "Waiting for log output...",
            else: "Start stream to view live VM console output"
        }
        icon_name="hero-command-line"
      />
    </div>

    <div :if={@active_tab == :metrics}>
      <div :if={@vm_metrics == []}>
        <.empty_state
          message="No telemetry data acquired for this container"
          icon_name="hero-chart-bar"
        />
      </div>
      <div :if={@vm_metrics != []} class="overflow-x-auto">
        <table class="table table-xs">
          <thead>
            <tr class="text-primary/70">
              <th class="tracking-wider">TIMESTAMP</th>
              <th class="tracking-wider">METRIC</th>
              <th class="tracking-wider">VALUE</th>
              <th class="tracking-wider">UNIT</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={m <- @vm_metrics} class="hover:bg-base-200/50">
              <td class="font-mono text-xs">
                {Calendar.strftime(m.recorded_at, "%Y-%m-%d %H:%M:%S")}
              </td>
              <td class="uppercase tracking-wider text-xs">{m.metric_type}</td>
              <td class="font-mono">{Float.round(m.value, 1)}</td>
              <td class="text-xs">{m.unit || "---"}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>

    <div :if={@active_tab == :diagnostics}>
      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <.dossier_card title="Access" subtitle="connection details">
          <:field label="SSH">ssh root@{@vm.guest_ip || "unknown"}</:field>
          <:field label="Process ID">{@vm.pid || "---"}</:field>
        </.dossier_card>

        <.dossier_card title="Resources" subtitle="allocated capacity">
          <:field label="Memory">{@vm.memory_mb || "---"} MB</:field>
          <:field label="CPU">{@vm.cpu_units || "---"} units</:field>
        </.dossier_card>
      </div>
    </div>
    """
  end
end
