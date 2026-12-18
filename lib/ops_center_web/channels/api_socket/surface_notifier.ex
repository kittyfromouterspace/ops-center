defmodule OpsCenterWeb.ApiSocket.SurfaceNotifier do
  @moduledoc """
  B-3024: turns internal `OpsCenter.PubSub.Broadcaster` events into
  invalidation events on the operator socket. One instance per node.

  ## Event shape

  A client receives only:

      Phoenix.Channel.push(socket, "changed", %{surface: "drift", at: "2026-..."})

  There is deliberately NO data payload — the client refetches the REST
  surface. Fleet-wide surfaces (drift, mission_control, alerts, incidents,
  pulse) all go to the single shared `api_socket:fleet` topic, so a burst of
  40 replica updates is one broadcast per surface, not 40 user iterations.

  Approvals are NOT fleet-wide: their audience is admins plus the members of
  the proposal's project (B-2317 rules), so they go to a per-user topic for
  allowed sockets only. Another project's approval existence never leaks to
  a non-member.

  ## Coalescing

  Each surface is throttled to at most one event per `@window_ms` window with
  a leading edge (first event emits immediately) and a trailing edge (events
  that arrive during a window cause one more emit when it closes). A
  20-in-a-second burst therefore becomes exactly 2 events for that surface.
  The window is a fixed 2s `send_after`, so the delay is bounded and a timer
  never grows with the number of events.
  """

  use GenServer

  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenterWeb.OperatorChannel

  @window_ms 2_000

  # Broadcaster topic -> fleet-wide surfaces it invalidates. The union of
  # these source topics is also what "pulse" listens to (drift + mission
  # control + alerts sources), matching the LiveViews' subscriptions.
  @source_surfaces %{
    replicas: ["drift", "mission_control", "pulse"],
    peer_health: ["drift", "pulse"],
    intents: ["mission_control", "pulse"],
    alerts: ["mission_control", "alerts", "pulse"],
    deployments: ["mission_control", "pulse"],
    build_queue: ["mission_control", "pulse"]
  }

  @doc "The surfaces this notifier can emit (kept in lockstep with the join reply)."
  def surfaces, do: OperatorChannel.surfaces()

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, Keyword.put_new(opts, :name, __MODULE__))
  end

  @impl true
  def init(:ok) do
    Enum.each(Map.keys(@source_surfaces) ++ [:approvals, :incidents], &Broadcaster.subscribe/1)
    {:ok, %{coalesce: %{}}}
  end

  # Broadcaster event: map the internal topic to one or more surfaces.
  @impl true
  def handle_info({topic, _payload}, state) when is_map_key(@source_surfaces, topic) do
    state =
      Enum.reduce(@source_surfaces[topic], state, fn surface, acc ->
        throttle(surface, acc)
      end)

    {:noreply, state}
  end

  def handle_info({:incidents, _payload}, state) do
    {:noreply, throttle("incidents", state)}
  end

  def handle_info({:approvals, payload}, state) do
    # The audience is resolved by the writing process (which owns the Ecto
    # sandbox in tests) and carried in the payload — this node-wide process
    # must never read the DB. Per-user throttling keeps the "at most once per
    # ~2s per surface" guarantee without ever notifying a socket that is not
    # allowed to know the approval exists.
    user_ids = Map.get(payload, :user_ids, [])

    state =
      Enum.reduce(user_ids, state, fn user_id, acc -> throttle({"approvals", user_id}, acc) end)

    {:noreply, state}
  end

  # Coalescing window closed for one (surface | {surface, user_id}) key.
  @impl true
  def handle_info({:flush, key}, state) do
    state =
      case Map.get(state.coalesce, key) do
        %{pending: true} ->
          emit(key)
          timer = Process.send_after(self(), {:flush, key}, @window_ms)
          put_in(state.coalesce[key], %{timer: timer, pending: false})

        _ ->
          %{state | coalesce: Map.delete(state.coalesce, key)}
      end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Leading edge emits now and starts a window; anything that arrives inside
  # the window only marks a trailing edge to emit when the timer fires.
  defp throttle(key, %{coalesce: coalesce} = state) do
    case Map.fetch(coalesce, key) do
      :error ->
        emit(key)
        timer = Process.send_after(self(), {:flush, key}, @window_ms)

        %{state | coalesce: Map.put(coalesce, key, %{timer: timer, pending: false})}

      {:ok, entry} ->
        %{state | coalesce: Map.put(coalesce, key, %{entry | pending: true})}
    end
  end

  defp emit({"approvals", user_id}) do
    broadcast("approvals", OperatorChannel.approvals_topic(user_id))
  end

  defp emit(surface) when is_binary(surface) do
    broadcast(surface, OperatorChannel.fleet_topic())
  end

  defp broadcast(surface, topic) do
    OpsCenterWeb.Endpoint.broadcast(topic, "changed", %{
      surface: surface,
      at: DateTime.to_iso8601(DateTime.utc_now())
    })
  end
end
