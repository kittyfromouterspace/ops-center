defmodule OpsCenter.VictoriaLogs.LogShipper do
  @moduledoc """
  Batching log shipper that collects log entries and flushes them to VictoriaLogs.

  Entries are buffered in memory and flushed either when the batch reaches
  `@max_batch_size` or every `@flush_interval` milliseconds, whichever comes first.

  Silently drops logs if VictoriaLogs is unreachable to avoid backpressure.
  """

  use GenServer

  @flush_interval 1_000
  @max_batch_size 100

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Enqueue a log entry for shipping. Non-blocking.
  """
  def ship(entry) when is_map(entry) do
    GenServer.cast(__MODULE__, {:log, entry})
  end

  # Server

  @impl true
  def init(_opts) do
    schedule_flush()
    {:ok, %{buffer: [], count: 0}}
  end

  @impl true
  def handle_cast({:log, entry}, state) do
    state = %{state | buffer: [entry | state.buffer], count: state.count + 1}

    if state.count >= @max_batch_size do
      {:noreply, flush(state)}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(:flush, state) do
    schedule_flush()
    {:noreply, flush(state)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp flush(%{buffer: []} = state), do: state

  defp flush(%{buffer: buffer}) do
    entries = Enum.reverse(buffer)

    Task.start(fn ->
      OpsCenter.VictoriaLogs.Client.ingest(entries)
    end)

    %{buffer: [], count: 0}
  end

  defp schedule_flush do
    Process.send_after(self(), :flush, @flush_interval)
  end
end
