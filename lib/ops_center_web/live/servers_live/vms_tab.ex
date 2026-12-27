defmodule OpsCenterWeb.ServersLive.VmsTab do
  @moduledoc """
  The VMs tab of Servers (B-5397; was `/vms`, VmsLive): every VM across the
  servers. Data and events for the tab; `ServersLive` owns the socket.
  """
  use OpsCenterWeb, :html

  alias OpsCenter.Ash.SafeRead

  @doc "Assigns `:vms`."
  def load(socket), do: assign(socket, :vms, load_vms(socket.assigns.current_user))

  @doc "PubSub messages that change the list."
  def refresh?({:vms, _payload}), do: true

  def refresh?({:fusebox_vm_events, %{event: event}}), do: event in [:started, :stopped, :crashed, :state_changed]

  def refresh?(_), do: false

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

  # B-867: these used to prefer Consul metadata; Consul has written none
  # since its 2026-06-17 decommission, so the real fields are the truth.
  defp service_type(vm), do: vm.image_path || "unknown"
  defp server_name(vm), do: (vm.server && vm.server.name) || "—"

  attr :vms, :list, required: true

  def tab(assigns) do
    ~H"""
    <div :if={@vms != []} class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
      <.dossier_card
        :for={vm <- @vms}
        title={vm.name}
        subtitle={"ID: #{vm.vm_id}"}
        status={vm.status}
        navigate={"/vms/#{vm.id}"}
      >
        <:field label="Service">{service_type(vm)}</:field>
        <:field label="Server">{server_name(vm)}</:field>
        <:field label="Address">{vm.guest_ip || "—"}</:field>
      </.dossier_card>
    </div>
    <div :if={@vms == []} id="vms-empty">
      <.empty_state message="No VMs yet." icon_name="hero-cpu-chip">
        <:action>
          A VM starts when a mission is deployed.
          <.link navigate="/missions" class="link link-primary">Go to Missions</.link>
        </:action>
      </.empty_state>
    </div>
    """
  end
end
