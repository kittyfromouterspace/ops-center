defmodule OpsCenter.Infrastructure.FuseboxEventBridge do
  @moduledoc """
  Bridges VM lifecycle events from remote Fusebox nodes to OpsCenter's local PubSub.

  On init, connects to each known Fusebox node and spawns a relay process that
  subscribes to `Fusebox.VM.subscribe_all()`. The relay forwards
  `{:vm_event, name, event, payload}` messages back to this GenServer via
  Erlang distribution `send/2`. The bridge then rebroadcasts on OpsCenter's
  local PubSub under the `:fusebox_vm_events` topic.

  Monitors relay processes and respawns them on death. Periodically checks for
  new or reconnected Fusebox nodes (every 15 seconds).
  """

  use GenServer

  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.PubSub.Broadcaster

  require Logger

  @check_interval to_timeout(second: 15)

  # ── Public API ──────────────────────────────────────────────────────

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Get the current state of relay connections (for debugging)."
  def status do
    GenServer.call(__MODULE__, :status)
  end

  # ── GenServer Callbacks ─────────────────────────────────────────────

  @impl true
  def init(_opts) do
    # Delay first connection attempt to let the cluster form
    Process.send_after(self(), :connect_relays, 5_000)
    schedule_check()

    {:ok, %{relays: %{}}}
  end

  @impl true
  def handle_call(:status, _from, state) do
    info =
      Enum.map(state.relays, fn {node, %{pid: pid, ref: ref}} ->
        %{node: node, pid: pid, ref: ref, alive: Process.alive?(pid)}
      end)

    {:reply, info, state}
  end

  @impl true
  def handle_info(:connect_relays, state) do
    state = ensure_relays(state)
    {:noreply, state}
  end

  def handle_info(:check_nodes, state) do
    state = ensure_relays(state)
    schedule_check()
    {:noreply, state}
  end

  # Relay process died — remove from state, will be respawned on next check
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Enum.find(state.relays, fn {_node, %{ref: r}} -> r == ref end) do
      {node, _} ->
        Logger.warning("FuseboxEventBridge: relay on #{node} died: #{inspect(reason)}, will respawn")

        relays = Map.delete(state.relays, node)
        # Try to respawn immediately
        Process.send_after(self(), :connect_relays, 1_000)
        {:noreply, %{state | relays: relays}}

      nil ->
        Logger.debug("FuseboxEventBridge: unknown DOWN from #{inspect(pid)}: #{inspect(reason)}")

        {:noreply, state}
    end
  end

  # Forwarded VM event from a relay process on a Fusebox node
  def handle_info({:vm_event, vm_name, event, payload}, state) do
    Broadcaster.broadcast(:fusebox_vm_events, vm_name, %{
      event: event,
      vm_name: vm_name,
      payload: payload
    })

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── Private ─────────────────────────────────────────────────────────

  defp schedule_check do
    Process.send_after(self(), :check_nodes, @check_interval)
  end

  defp ensure_relays(state) do
    target_nodes = fusebox_nodes()

    relays =
      Enum.reduce(target_nodes, state.relays, fn node, relays ->
        if Map.has_key?(relays, node) do
          relays
        else
          case spawn_relay(node) do
            {:ok, pid, ref} ->
              Logger.info("FuseboxEventBridge: relay connected on #{node}")
              Map.put(relays, node, %{pid: pid, ref: ref})

            {:error, reason} ->
              Logger.warning("FuseboxEventBridge: failed to spawn relay on #{node}: #{inspect(reason)}")

              relays
          end
        end
      end)

    # Clean up relays for nodes no longer in config
    relays =
      relays
      |> Enum.filter(fn {node, _} -> node in target_nodes end)
      |> Map.new()

    %{state | relays: relays}
  end

  defp spawn_relay(node) do
    bridge_pid = self()

    # Set the Fusebox cookie so we can connect
    FirecrackerManager.ensure_fusebox_cookie(node)

    # Check if the node is reachable first
    case Node.ping(node) do
      :pang ->
        {:error, :node_unreachable}

      :pong ->
        # Spawn a long-lived process on the remote Fusebox node that subscribes
        # to all VM events and forwards them back to this bridge process.
        relay_pid =
          Node.spawn(node, fn ->
            # Subscribe to all VM events on the Fusebox node
            :ok = apply(Fusebox.VM, :subscribe_all, [])

            # Loop forever, forwarding events to the bridge
            relay_loop(bridge_pid)
          end)

        if is_pid(relay_pid) do
          ref = Process.monitor(relay_pid)
          {:ok, relay_pid, ref}
        else
          {:error, :spawn_failed}
        end
    end
  end

  # This function runs on the remote Fusebox node
  defp relay_loop(bridge_pid) do
    receive do
      {:vm_event, _name, _event, _payload} = msg ->
        send(bridge_pid, msg)
        relay_loop(bridge_pid)

      _ ->
        relay_loop(bridge_pid)
    end
  end

  defp fusebox_nodes do
    Enum.map(FirecrackerManager.configured_servers(), &FirecrackerManager.fusebox_node/1)
  end
end
