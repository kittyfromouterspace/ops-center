defmodule OpsCenter.Addons.Monitor do
  @moduledoc """
  Refreshes the add-on registry's manifest cache every 60 s (B-5059), so
  page renders read health from the cache instead of calling add-ons.
  Started unless `config :ops_center, :start_addon_monitor, false` (tests).
  """
  use GenServer

  @interval_ms 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    send(self(), :refresh)
    {:ok, nil}
  end

  @impl true
  def handle_info(:refresh, state) do
    OpsCenter.Addons.refresh()
    Process.send_after(self(), :refresh, @interval_ms)
    {:noreply, state}
  end
end
