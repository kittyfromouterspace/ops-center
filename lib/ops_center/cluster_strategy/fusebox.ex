defmodule OpsCenter.ClusterStrategy.Fusebox do
  @moduledoc """
  libcluster strategy for maintaining connections to Fusebox nodes.

  Fusebox runs a different Erlang cookie than OpsCenter, so we must call
  `Node.set_cookie/2` on each target before connecting. This strategy polls
  periodically and uses libcluster's built-in node monitoring for immediate
  reconnection on nodedown.

  ## Configuration

      config :libcluster,
        topologies: [
          fusebox: [
            strategy: OpsCenter.ClusterStrategy.Fusebox,
            config: [
              nodes: [:"fusebox@10.80.1.1", :"fusebox@10.80.2.1"],
              cookie: :my_fusebox_cookie,
              polling_interval: 15_000
            ]
          ]
        ]

  Post-2026-05-19 the mgmt VXLAN (10.10.100.0/24) was retired; Fusebox
  cluster traffic runs exclusively over WireGuard (10.80.X.1).
  """

  use GenServer

  alias Cluster.Strategy.State

  @default_polling_interval 15_000

  def start_link([%State{} = state]) do
    GenServer.start_link(__MODULE__, [state])
  end

  @impl true
  def init([%State{config: config} = state]) do
    cookie = Keyword.fetch!(config, :cookie)
    nodes = Keyword.get(config, :nodes, [])
    interval = Keyword.get(config, :polling_interval, @default_polling_interval)

    # Set cookie on all target nodes before first connect
    set_cookies(nodes, cookie)

    new_state = %{
      state: state,
      nodes: nodes,
      cookie: cookie,
      interval: interval
    }

    {:ok, new_state, 0}
  end

  @impl true
  def handle_info(:timeout, state) do
    handle_info(:poll, state)
  end

  def handle_info(:poll, %{state: cluster_state, nodes: nodes, cookie: cookie, interval: interval} = state) do
    # Ensure cookies are set (they can be cleared after a failed connection attempt)
    set_cookies(nodes, cookie)

    Cluster.Strategy.connect_nodes(
      cluster_state.topology,
      cluster_state.connect,
      cluster_state.list_nodes,
      nodes
    )

    Process.send_after(self(), :poll, interval)
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp set_cookies(nodes, cookie) do
    for node <- nodes do
      Node.set_cookie(node, cookie)
    end
  end
end
