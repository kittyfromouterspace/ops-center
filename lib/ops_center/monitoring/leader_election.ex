defmodule OpsCenter.Monitoring.LeaderElection do
  @moduledoc """
  Monitoring leadership — sourced from Oban's `Oban.Peers.Global` peer (B-491).

  ## Why it follows the Oban peer

  Alert dispatch runs inside the `MonitoringTick` **Oban cron job**, which Oban
  only executes on its peer leader. Historically this module ran its *own*
  independent `:global` election, so "the node allowed to dispatch" and "the
  node that actually runs the tick" were two separate elections that could —
  and did (2026-07-08, monitoring blind for ~30 min) — land on different nodes.
  When they diverged, the tick ran on the Oban leader, saw `leader?() == false`
  (the *other* node held the `:global` name), and no-op'd every minute:
  `AlertManager` also dropped the findings cast to it because its own
  `:global`-derived leader flag was false. Monitoring went silent with no rule
  hung and Oban's job counts looking healthy.

  The fix removes the second election: `leader?/0` now returns
  `Oban.Peer.leader?(Oban)`, so the node running the cron **is** the node
  allowed to dispatch, by construction — the two can no longer diverge. Oban
  itself uses `Oban.Peers.Global` (distributed Erlang, not the DB — see
  `OpsCenter.Application.oban_opts/1`), so this keeps the "zero external
  dependencies, released on node death" properties that motivated `:global`.

  ## What this GenServer still does

  It polls `leader?/0` and broadcasts `{:leader_changed, node() | nil}` on
  `"monitoring:leader"` when *this* node's leadership transitions, so the
  transition-driven hooks keep working (`AlertManager` rehydrates the SLI
  window on promotion; `DispatchWatchdog` restarts its deadman clock). Those
  hooks tolerate the ≤5s poll lag; the `leader?/0` guards used on the hot
  path read Oban directly and are always live.
  """

  use GenServer

  require Logger

  @poll_interval_ms 5_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns `true` if this node is the current monitoring leader — i.e. the
  Oban `Global` peer leader, the single node on which the `MonitoringTick`
  cron runs. Fails closed (`false`) if the peer can't be reached.
  """
  @spec leader?() :: boolean()
  def leader? do
    Oban.Peer.leader?(Oban)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc """
  The node currently leading, or `nil` if no leader can be determined.

  B-1425: `leader?/0` answers "am I it", which is only enough to decide
  whether to act locally. Routing work TO the leader needs its identity.
  Fails closed (`nil`) exactly as `leader?/0` fails closed.
  """
  @spec leader_node() :: node() | nil
  def leader_node do
    resolve_leader(Oban.Peer.get_leader(Oban))
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @doc """
  Resolve whatever `Oban.Peer.get_leader/2` returned to a real node atom.

  It returns the node name as a STRING, not a node atom. Handing that straight
  to `GenServer.cast({name, node})` raises ArgumentError — cast/2 requires an
  atom. Resolving against the nodes we are actually connected to (rather than
  `String.to_atom/1`) avoids minting atoms from a remote-supplied value, and
  makes a leader we cannot reach resolve to nil — fail closed, instead of a
  name we could never send to anyway.

  Split out from `leader_node/0` so the string case is testable: there is no
  Oban peer in the test environment, which is exactly why the first cut of
  this shipped broken. Every test took the nil fallback and the routing path
  never once ran.
  """
  @spec resolve_leader(term()) :: node() | nil
  def resolve_leader(nil), do: nil
  def resolve_leader(leader) when is_atom(leader), do: leader

  def resolve_leader(leader) when is_binary(leader), do: Enum.find([node() | Node.list()], &(to_string(&1) == leader))

  def resolve_leader(_other), do: nil

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(OpsCenter.PubSub, "monitoring:leader")
    schedule_poll()
    {:ok, %{leader?: leader?()}}
  end

  @impl true
  def handle_info(:poll, state) do
    now_leader? = leader?()

    if now_leader? != state.leader? do
      Logger.info(
        "LeaderElection: this node #{if now_leader?, do: "became", else: "is no longer"} " <>
          "the monitoring leader (Oban Global peer)"
      )

      broadcast_leader_change(if now_leader?, do: node())
    end

    schedule_poll()
    {:noreply, %{state | leader?: now_leader?}}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  ## Private

  defp schedule_poll do
    Process.send_after(self(), :poll, @poll_interval_ms)
  end

  defp broadcast_leader_change(node_name) do
    Phoenix.PubSub.broadcast(
      OpsCenter.PubSub,
      "monitoring:leader",
      {:leader_changed, node_name}
    )
  end
end
