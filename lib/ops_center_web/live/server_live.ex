defmodule OpsCenterWeb.ServerLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.MetricHelpers
  alias OpsCenter.Domain.Server
  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenterWeb.ErrorMessage

  require Ash.Query

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        case SafeRead.get(Server, id, actor: socket.assigns.current_user) do
          {:ok, server} when not is_nil(server) ->
            if connected?(socket) do
              Broadcaster.subscribe(:metrics, id)
            end

            vms =
              case OpsCenter.Domain.Vm
                   |> Ash.Query.filter(server_id == ^id)
                   |> SafeRead.read(actor: socket.assigns.current_user) do
                {:ok, vs} -> vs
                _ -> []
              end

            metrics = MetricHelpers.latest_for_server(id)
            metric_history = MetricHelpers.history_for_server(id)

            {:ok,
             assign(socket,
               page_title: server.name,
               server: server,
               vms: vms,
               metrics: metrics,
               metric_history: metric_history,
               active_tab: :overview
             )}

          _ ->
            {:ok,
             socket
             |> put_flash(:error, "NODE NOT FOUND IN REGISTRY")
             |> push_navigate(to: ~p"/servers")}
        end
    end
  end

  @impl true
  def handle_info({:metrics, payload}, socket) do
    metrics = %{
      cpu: Map.get(payload, :cpu, socket.assigns.metrics.cpu),
      memory: Map.get(payload, :memory, socket.assigns.metrics.memory),
      disk: Map.get(payload, :disk, socket.assigns.metrics.disk),
      network: socket.assigns.metrics.network
    }

    {:noreply, assign(socket, metrics: metrics)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, active_tab: String.to_existing_atom(tab))}
  end

  def handle_event("drain", _params, socket) do
    server = socket.assigns.server
    actor = socket.assigns.current_user

    case ErrorMessage.attempt(fn -> Server.drain(server.id, actor: actor) end) do
      {:ok, _} ->
        {:noreply, socket |> reload_server() |> put_flash(:info, "#{server.name} is draining.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, ErrorMessage.message(reason, "#{server.name} was not drained"))}
    end
  end

  def handle_event("bring_online", _params, socket) do
    server = socket.assigns.server
    actor = socket.assigns.current_user

    case ErrorMessage.attempt(fn -> Server.bring_online(server.id, actor: actor) end) do
      {:ok, _} ->
        {:noreply, socket |> reload_server() |> put_flash(:info, "#{server.name} is online.")}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           ErrorMessage.message(reason, "#{server.name} was not brought online")
         )}
    end
  end

  # B-5399: the buttons follow the status, so read it again after an action.
  defp reload_server(socket) do
    case SafeRead.get(Server, socket.assigns.server.id, actor: socket.assigns.current_user) do
      {:ok, server} when not is_nil(server) -> assign(socket, server: server)
      _ -> socket
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header title={@server.name} subtitle={"#{@server.role} // #{@server.ip_address}"}>
      <:actions>
        <.status_badge status={@server.status} class="badge-lg" />
        <%!-- B-5399: only the action that fits the status, and it asks first. --%>
        <.button
          :if={@server.status == :online and can?(@current_user, :admin)}
          id="server-drain"
          variant="danger"
          size="sm"
          phx-click="drain"
          confirm={"Drain #{@server.name}? No new work is placed on it until you bring it online again."}
        >
          Drain
        </.button>
        <.button
          :if={@server.status != :online and can?(@current_user, :admin)}
          id="server-bring-online"
          variant="primary"
          size="sm"
          phx-click="bring_online"
          confirm={"Bring #{@server.name} online? New work can be placed on it again."}
        >
          Bring online
        </.button>
      </:actions>
    </.page_header>

    <.tab_nav
      tabs={[
        {"OVERVIEW", :overview},
        {"CONTAINERS", :vms},
        {"TELEMETRY", :metrics},
        {"MAINTENANCE", :maintenance}
      ]}
      active_tab={@active_tab}
    />

    <div :if={@active_tab == :overview}>
      <div class="grid grid-cols-2 md:grid-cols-4 gap-4 mb-6">
        <.metric_gauge label="CPU" value={@metrics.cpu} />
        <.metric_gauge label="Memory" value={@metrics.memory} />
        <.metric_gauge label="Disk" value={@metrics.disk} />
        <.metric_gauge label="Network" value={@metrics.network} />
      </div>

      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <.dossier_card title="Node Identity" subtitle="network configuration">
          <:field label="Hostname">{@server.hostname}</:field>
          <:field label="IP Address">{@server.ip_address}</:field>
          <:field label="Type">
            {if @server.host_type == :vm, do: "VM (no fusebox)", else: "Server (fusebox)"}
          </:field>
          <:field label="Wireguard IP">{@server.wireguard_ip || "off-mesh"}</:field>
          <:field label="Containers">{length(@vms)} units</:field>
        </.dossier_card>

        <.dossier_card title="Hardware Specs" subtitle="resource allocation">
          <:field label="CPU">{@server.cpu_count || "---"} cores</:field>
          <:field label="Memory">{@server.memory_gb || "---"} GB</:field>
          <:field label="Disk">{@server.disk_gb || "---"} GB</:field>
        </.dossier_card>
      </div>
    </div>

    <div :if={@active_tab == :vms}>
      <div :if={@vms != []} class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
        <.dossier_card
          :for={vm <- @vms}
          title={vm.name}
          subtitle={"ID: #{vm.vm_id}"}
          status={vm.status}
          navigate={"/vms/#{vm.id}"}
        >
          <:field label="Guest IP">{vm.guest_ip || "---"}</:field>
          <:field label="Memory">{vm.memory_mb || "---"} MB</:field>
          <:field label="CPU">{vm.cpu_units || "---"} units</:field>
          <:field label="Image">{vm.image_path || "default"}</:field>
        </.dossier_card>
      </div>
      <.empty_state :if={@vms == []} message="No containers deployed on this node" />
    </div>

    <div :if={@active_tab == :metrics}>
      <div :if={@metric_history == []}>
        <.empty_state
          message="No telemetry data acquired // Awaiting collection"
          icon_name="hero-chart-bar"
        />
      </div>
      <div :if={@metric_history != []} class="overflow-x-auto">
        <table class="table table-xs">
          <thead>
            <tr class="text-primary/70">
              <th class="tracking-wider">TIMESTAMP</th>
              <th class="tracking-wider">METRIC</th>
              <th class="tracking-wider">VALUE</th>
              <th class="tracking-wider">SOURCE</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={m <- @metric_history} class="hover:bg-base-200/50">
              <td class="font-mono text-xs">
                {Calendar.strftime(m.recorded_at, "%Y-%m-%d %H:%M:%S")}
              </td>
              <td class="uppercase tracking-wider text-xs">{m.metric_type}</td>
              <td class="font-mono">{Float.round(m.value, 1)}%</td>
              <td class="text-xs text-base-content/50">{m.labels["source"] || "---"}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>

    <div :if={@active_tab == :maintenance}>
      <.empty_state message="No maintenance windows scheduled" icon_name="hero-clock" />
    </div>
    """
  end
end
