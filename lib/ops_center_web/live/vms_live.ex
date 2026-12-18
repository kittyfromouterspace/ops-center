defmodule OpsCenterWeb.VmsLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.PubSub.Broadcaster

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Broadcaster.subscribe(:vms)
      Broadcaster.subscribe(:fusebox_vm_events)
    end

    vms = load_vms(socket.assigns.current_user)
    {:ok, assign(socket, page_title: "Containers", vms: vms)}
  end

  @impl true
  def handle_info({:vms, _payload}, socket) do
    {:noreply, assign(socket, vms: load_vms(socket.assigns.current_user))}
  end

  def handle_info({:fusebox_vm_events, %{event: event}}, socket)
      when event in [:started, :stopped, :crashed, :state_changed] do
    {:noreply, assign(socket, vms: load_vms(socket.assigns.current_user))}
  end

  def handle_info({:fusebox_vm_events, _payload}, socket), do: {:noreply, socket}

  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("restart_vm", %{"id" => id}, socket) do
    {:noreply, put_flash(socket, :info, "RESTART INITIATED // Container #{id}")}
  end

  def handle_event("view_logs", %{"id" => id}, socket) do
    {:noreply, push_navigate(socket, to: "/vms/#{id}")}
  end

  defp load_vms(user) do
    case SafeRead.read(OpsCenter.Domain.Vm, actor: user) do
      {:ok, vms} ->
        try do
          case Ash.load(vms, :server, actor: user) do
            {:ok, loaded} -> loaded
            _ -> vms
          end
        rescue
          _ -> vms
        end

      _ ->
        []
    end
  end

  # B-867: each of these used to prefer a Consul metadata key and fall back to
  # the real field. Consul has not written that metadata since the 2026-06-17
  # decommission and the B-867 migration strips what was left, so the preferred
  # branch was dead weight that only ever shadowed the true value.
  defp service_type(vm), do: vm.image_path || "unknown"

  defp node_name(vm), do: (vm.server && vm.server.name) || "---"

  # A "Port" field stood here, sourced ONLY from Consul's `consul_port`
  # metadata. Nothing has written it since the 2026-06-17 decommission and the
  # Vm resource has no port of its own, so it could only ever render "---".

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header title="Containers" subtitle="All containers across nodes // Fleet overview" />

    <div :if={@vms != []} class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
      <.dossier_card
        :for={vm <- @vms}
        title={vm.name}
        subtitle={"ID: #{vm.vm_id}"}
        status={vm.status}
        navigate={"/vms/#{vm.id}"}
      >
        <:actions>
          <.action_button label="Restart" event="restart_vm" value={vm.id} size="xs" />
        </:actions>
        <:field label="Service">{service_type(vm)}</:field>
        <:field label="Node">{node_name(vm)}</:field>
        <:field label="Address">{vm.guest_ip || "---"}</:field>
      </.dossier_card>
    </div>
    <.empty_state
      :if={@vms == []}
      message="No containers registered // Deploy to initialize"
      icon_name="hero-cpu-chip"
    />
    """
  end
end
