defmodule OpsCenter.Watch.PairingPollRegistry do
  @moduledoc """
  B-3025: bounds concurrent held watch-pairing polls per client IP.

  A held poll parks a request for up to `watch_pairing_poll_hold_ms` (~20 s by
  default). Without a bound, one client could pin a request per poll and
  starve the web pool. The controller acquires a slot only when a poll is
  about to hold, and releases it in an `after` on every exit path; past the
  cap it answers immediately without holding.
  """
  use GenServer

  @default_max_per_ip 2

  @doc "Starts the registry, registered under this module's name."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Reserves a held-poll slot for `key` (the client IP string).

  Returns `:ok` or `:over_cap`.
  """
  def acquire(key), do: GenServer.call(__MODULE__, {:acquire, key})

  @doc "Releases one held-poll slot for `key`. Safe to call with no slot held."
  def release(key), do: GenServer.call(__MODULE__, {:release, key})

  @doc "Current number of held slots for `key` — used by tests/observability."
  def count(key), do: GenServer.call(__MODULE__, {:count, key})

  @impl true
  def init(_opts) do
    {:ok, %{}}
  end

  @impl true
  def handle_call({:acquire, key}, _from, counts) do
    used = Map.get(counts, key, 0)

    if used < max_per_ip() do
      {:reply, :ok, Map.put(counts, key, used + 1)}
    else
      {:reply, :over_cap, counts}
    end
  end

  def handle_call({:release, key}, _from, counts) do
    counts =
      case Map.get(counts, key, 0) do
        n when n <= 1 -> Map.delete(counts, key)
        n -> Map.put(counts, key, n - 1)
      end

    {:reply, :ok, counts}
  end

  def handle_call({:count, key}, _from, counts) do
    {:reply, Map.get(counts, key, 0), counts}
  end

  # Deliberately read per call, not cached in state: runtime config and
  # Application.put_env in tests must take effect without a restart.
  defp max_per_ip do
    case Application.get_env(:ops_center, :watch_pairing_poll_max_per_ip, @default_max_per_ip) do
      max when is_integer(max) and max >= 0 -> max
      _ -> @default_max_per_ip
    end
  end
end
