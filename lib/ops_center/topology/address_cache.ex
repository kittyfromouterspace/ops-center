defmodule OpsCenter.Topology.AddressCache do
  @moduledoc """
  B-4868: keeps `OpsCenter.Topology` in step with the `servers` table.

  Every refresh reads each server's `wireguard_ip`, merges the valid ones into
  the topology (`:server_addresses`) and, when `TOPOLOGY_CACHE_FILE` is set,
  writes them to that file atomically so the next boot's `config/runtime.exs`
  dials the table's addresses before the database is reachable.
  """
  use GenServer

  alias OpsCenter.Domain.Server
  alias OpsCenter.Topology

  require Logger

  @interval to_timeout(minute: 5)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Read the servers table, update the topology and write the cache file (if `path`)."
  @spec refresh(String.t() | nil) :: {:ok, map()} | {:error, term()}
  def refresh(path \\ Application.get_env(:ops_center, :topology_cache_file)) do
    # authz: system read of host addresses for the dial path; no user involved.
    with {:ok, servers} <- Ash.read(Server, authorize?: false) do
      addresses =
        for %{name: name, wireguard_ip: ip} <- servers,
            Topology.valid_ip?(ip),
            into: %{},
            do: {name, ip}

      Topology.put_server_addresses(addresses)
      write(path, addresses)
      {:ok, addresses}
    end
  end

  defp write(nil, _), do: :ok

  # The path is the operator's TOPOLOGY_CACHE_FILE, never request input.
  # sobelow_skip ["Traversal.FileModule"]
  defp write(path, addresses) do
    tmp = path <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, :json.encode(addresses)),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} ->
        Logger.warning("Topology.AddressCache: could not write #{path}: #{inspect(reason)}")
    end
  end

  @impl true
  def init(_opts) do
    send(self(), :refresh)
    {:ok, nil}
  end

  @impl true
  def handle_info(:refresh, state) do
    case refresh() do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("Topology.AddressCache: refresh failed: #{inspect(reason)}")
    end

    Process.send_after(self(), :refresh, @interval)
    {:noreply, state}
  rescue
    e ->
      Logger.warning("Topology.AddressCache: refresh crashed: #{Exception.message(e)}")
      Process.send_after(self(), :refresh, @interval)
      {:noreply, state}
  end
end
