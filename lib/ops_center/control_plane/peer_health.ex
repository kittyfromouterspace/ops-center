defmodule OpsCenter.ControlPlane.PeerHealth do
  @moduledoc """
  Periodic Fusebox-peer reachability probe.

  Pings every configured `fusebox@<mgmt_ip>` node every `@interval_ms`
  and remembers the result. The /drift dashboard reads `snapshot/0` so
  a missing cluster overlay (e.g. a host rebooted before its
  systemd-networkd files existed, or its mgmt VXLAN got torn down)
  shows up as a red banner instead of being hidden inside a flood of
  `:artifact_not_present` actuator errors.

  Why a separate probe rather than reading `Reconciler.Decision`s:
  the reconciler only flags peer trouble *per project* via
  `:node_unreachable`/`:artifact_not_present`. Operators want to see
  the underlying network problem once, at the top of the page, not
  three rows per project.

  Broadcasts `{:peer_health, snapshot}` on PubSub topic `:peer_health`
  whenever a peer's status flips, so the LiveView can update without
  polling.
  """

  use GenServer

  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.PubSub.Broadcaster

  require Logger

  @interval_ms 30_000

  defmodule Status do
    @moduledoc """
    One peer's latest probe result.

    `checked_at` is when the LAST PROBE RAN — it is refreshed every tick
    regardless of outcome, so it says nothing about how long a peer has been
    sick. `unreachable_since` is the separate fact: the moment the peer first
    probed `:unreachable` in the current run of bad probes, `nil` whenever the
    peer is reachable. Anything asking "has this been down long enough to
    page?" must read `unreachable_since`, never `checked_at` (B-1063: reading
    `checked_at` made `FuseboxPeerUnreachable` structurally unable to fire —
    it could only be satisfied when the probe itself had stopped).
    """
    @derive Jason.Encoder
    defstruct [:server, :node, :status, :latency_ms, :checked_at, :error, :unreachable_since]
  end

  ## Public API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Snapshot of the latest probe result, keyed by server name.

  Returns `%{"server4" => %Status{}, "server5" => %Status{}}` — never
  `nil`, even before the first tick (entries are seeded with
  `status: :unknown`).
  """
  @spec snapshot() :: %{optional(String.t()) => %Status{}}
  def snapshot do
    GenServer.call(__MODULE__, :snapshot)
  end

  @doc """
  Force an immediate probe instead of waiting for the next tick.
  Used by tests and manual `/drift` refresh.
  """
  def probe_now do
    GenServer.cast(__MODULE__, :probe_now)
  end

  ## GenServer

  @impl true
  def init(_opts) do
    schedule_tick()
    send(self(), :probe)
    {:ok, %{statuses: seed_statuses()}}
  end

  @impl true
  def handle_call(:snapshot, _from, state), do: {:reply, state.statuses, state}

  @impl true
  def handle_cast(:probe_now, state), do: {:noreply, do_probe(state)}

  @impl true
  def handle_info(:probe, state) do
    schedule_tick()
    {:noreply, do_probe(state)}
  end

  def handle_info(_, state), do: {:noreply, state}

  ## Internals

  defp schedule_tick, do: Process.send_after(self(), :probe, @interval_ms)

  defp seed_statuses do
    Map.new(
      FirecrackerManager.configured_servers(),
      &{&1, %Status{server: &1, node: FirecrackerManager.fusebox_node(&1), status: :unknown}}
    )
  end

  defp do_probe(state) do
    new_statuses =
      Enum.reduce(FirecrackerManager.configured_servers(), state.statuses, fn server, acc ->
        node = FirecrackerManager.fusebox_node(server)
        FirecrackerManager.ensure_fusebox_cookie(node)

        {status, latency_ms, error} = ping(node)

        prev = Map.get(acc, server)

        now = DateTime.utc_now()

        new = %Status{
          server: server,
          node: node,
          status: status,
          latency_ms: latency_ms,
          error: error,
          checked_at: now,
          unreachable_since: unreachable_since(prev, status, now)
        }

        if !prev || prev.status != new.status do
          Logger.info(
            "PeerHealth #{server} #{status_log(prev && prev.status)} → #{status_log(status)} node=#{node} latency_ms=#{inspect(latency_ms)} error=#{inspect(error)}"
          )

          Broadcaster.broadcast(:peer_health, %{
            event: :status_change,
            server: server,
            status: status
          })
        end

        Map.put(acc, server, new)
      end)

    %{state | statuses: new_statuses}
  end

  @doc """
  Sticky start-of-outage stamp: set on the first bad probe, carried unchanged
  across every subsequent bad probe (so the duration grows), and cleared the
  moment the peer answers again. `:unknown` — the pre-first-tick seed — is not
  an outage.

  Public so the stickiness can be asserted without running the GenServer against
  live nodes. This is the fact `FuseboxPeerUnreachable` reads; that rule was
  broken for as long as it existed because it read `checked_at` instead, which
  is refreshed on every probe whatever the outcome.
  """
  @spec unreachable_since(%Status{} | nil, atom(), DateTime.t()) :: DateTime.t() | nil
  def unreachable_since(prev, status, now)

  def unreachable_since(_prev, status, _now) when status != :unreachable, do: nil

  def unreachable_since(%Status{unreachable_since: %DateTime{} = since}, _status, _now), do: since

  def unreachable_since(_prev, _status, now), do: now

  defp ping(node) do
    started = System.monotonic_time(:microsecond)

    case Node.ping(node) do
      :pong ->
        latency_us = System.monotonic_time(:microsecond) - started
        {:ok, div(latency_us, 1000), nil}

      :pang ->
        {:unreachable, nil, "Node.ping/1 returned :pang"}
    end
  rescue
    err ->
      {:error, nil, Exception.message(err)}
  end

  defp status_log(nil), do: "unknown"
  defp status_log(s), do: to_string(s)
end
