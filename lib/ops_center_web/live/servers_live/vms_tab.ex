defmodule OpsCenterWeb.ServersLive.VmsTab do
  @moduledoc """
  The VMs tab of Servers (B-5397; was `/vms`, VmsLive): every VM across the
  servers, from heartbeats (B-73). Data and events for the tab; `ServersLive`
  owns the socket.

  Every replica's heartbeat is a `:replicas` message, so the tab reads the
  list at most once per `@pause_ms`: the first message reads at once, and the
  ones during the pause share one read at its end.
  """
  use OpsCenterWeb, :html

  import OpsCenterWeb.VmCards

  alias OpsCenter.Fleet.LiveVms

  @pause_ms 5_000

  @doc "Assigns `:vms`: the rows, or `:error` when they could not be read."
  def load(socket) do
    vms =
      case LiveVms.list(actor: socket.assigns.current_user) do
        {:ok, rows} -> rows
        {:error, _} -> :error
      end

    assign(socket, :vms, vms)
  end

  @doc "Handles a message for the tab; any other message leaves the socket as it is."
  def handle_message(:reload_vms, socket) do
    if socket.assigns[:vms_reload] == :due,
      do: reload(socket),
      else: assign(socket, :vms_reload, nil)
  end

  def handle_message(msg, socket) do
    cond do
      not refresh?(msg) -> socket
      socket.assigns[:vms_reload] -> assign(socket, :vms_reload, :due)
      true -> reload(socket)
    end
  end

  defp reload(socket) do
    Process.send_after(self(), :reload_vms, @pause_ms)
    socket |> assign(:vms_reload, :paused) |> load()
  end

  defp refresh?({:replicas, _payload}), do: true
  defp refresh?({:vms, _payload}), do: true

  defp refresh?({:fusebox_vm_events, %{event: event}}), do: event in [:started, :stopped, :crashed, :state_changed]

  defp refresh?(_), do: false

  attr :vms, :any, required: true

  def tab(assigns) do
    ~H"""
    <.vm_cards vms={@vms}>
      <:empty>
        <.empty_state message="No VMs yet." icon_name="hero-cpu-chip">
          <:action>
            A VM starts when a mission is deployed.
            <.link navigate="/missions" class="link link-primary">Go to Missions</.link>
          </:action>
        </.empty_state>
      </:empty>
    </.vm_cards>
    """
  end
end
