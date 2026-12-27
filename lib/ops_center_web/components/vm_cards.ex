defmodule OpsCenterWeb.VmCards do
  @moduledoc """
  The VM cards of the Servers page (VMs tab) and of one server's page (B-73),
  from `OpsCenter.Fleet.LiveVms.list/1`.

  A card links to the VM's mission: that page lists the replicas and has the
  actions that work on them.
  """
  use OpsCenterWeb, :html

  attr :vms, :any,
    required: true,
    doc: "the rows of `LiveVms.list/1`, or `:error` when the read failed"

  slot :empty, required: true, doc: "what to show when there are no VMs"

  def vm_cards(%{vms: :error} = assigns) do
    ~H"""
    <div id="vms-error">
      <.empty_state
        message="The VMs could not be read. Reload the page to try again."
        icon_name="hero-exclamation-triangle"
      />
    </div>
    """
  end

  def vm_cards(%{vms: []} = assigns) do
    ~H"""
    <div id="vms-empty">{render_slot(@empty)}</div>
    """
  end

  def vm_cards(assigns) do
    ~H"""
    <div id="vms" class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
      <.dossier_card
        :for={vm <- @vms}
        title={vm.name}
        subtitle={vm.mission}
        status={vm.health}
        navigate={"/missions/#{vm.mission_slug}"}
      >
        <:field label="Server">{vm.server || "—"}</:field>
        <:field label="Address">{vm.ip || "—"}</:field>
        <:field label="Version">{vm.version || "—"}</:field>
        <:field label="Last heartbeat"><.time at={vm.last_heartbeat_at} format={:relative} /></:field>
      </.dossier_card>
    </div>
    """
  end
end
