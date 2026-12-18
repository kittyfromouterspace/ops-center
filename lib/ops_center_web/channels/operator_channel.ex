defmodule OpsCenterWeb.OperatorChannel do
  @moduledoc """
  B-3023/B-3024: the operator's own invalidation channel.

  A client joins exactly one topic — `operator:<its own user id>` — and gets
  a join reply carrying the server's current time and the surfaces it can
  expect invalidation events for on a newer server. No data payloads travel
  over this socket: a `changed` event only tells the client to refetch the
  corresponding REST surface.

  On join the channel process subscribes to two server-side PubSub topics:

    * `api_socket:fleet` (one shared topic) for fleet-wide surfaces;
    * `api_socket:approvals:<user_id>` for the per-user approvals surface.

  `OpsCenterWeb.ApiSocket.SurfaceNotifier` broadcasts `changed` on those
  topics; `handle_info/2` forwards them to the client with `push/3`. Neither
  topic is joinable by a client (the `operator:*` pattern does not match the
  `api_socket:*` prefix), so the only way in is through this channel.
  """
  use Phoenix.Channel

  alias Phoenix.Socket.Broadcast

  # The canonical surface list. B-3024: kept here as the single source of
  # truth for the join reply; SurfaceNotifier.surfaces/0 mirrors it and is
  # asserted equal in tests.
  @surfaces ["drift", "mission_control", "alerts", "incidents", "pulse", "approvals"]

  @doc "The surfaces this socket can receive invalidation events for."
  def surfaces, do: @surfaces

  @doc "The single shared PubSub topic for fleet-wide surfaces."
  def fleet_topic, do: "api_socket:fleet"

  @doc "The per-user PubSub topic for the (non-fleet-wide) approvals surface."
  def approvals_topic(user_id), do: "api_socket:approvals:#{user_id}"

  @impl true
  def join("operator:" <> user_id, _payload, socket) do
    if user_id == socket.assigns.user.id do
      # Subscribe the channel process, not the socket transport. Broadcasts
      # on these topics arrive as %Broadcast{} in handle_info/2 and are
      # forwarded to the client as a `changed` push.
      OpsCenterWeb.Endpoint.subscribe(fleet_topic())
      OpsCenterWeb.Endpoint.subscribe(approvals_topic(socket.assigns.user.id))

      {:ok,
       %{
         server_time: DateTime.to_iso8601(DateTime.utc_now()),
         surfaces: @surfaces
       }, socket}
    else
      {:error, %{reason: "unauthorized"}}
    end
  end

  # Invalidation-only socket: clients never push data or commands here.
  @impl true
  def handle_in(_event, _payload, socket), do: {:noreply, socket}

  @impl true
  def handle_info(%Broadcast{event: "changed", payload: payload}, socket) do
    push(socket, "changed", payload)
    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}
end
