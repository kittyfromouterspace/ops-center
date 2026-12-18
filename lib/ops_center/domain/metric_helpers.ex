defmodule OpsCenter.Domain.MetricHelpers do
  @moduledoc """
  Shared helpers for querying and enriching resources with latest metrics.
  """

  alias OpsCenter.Domain.Metric

  require Ash.Query

  # B-2567: how far back "latest" looks. Host rows land once a minute, so 15
  # minutes always holds the newest of each type; a host silent for longer
  # reads 0.0 here, and HostSilent is the rule that says why.
  @recent_minutes 15

  @doc """
  The metric rows of the last `minutes` (B-2567). Every "latest value" reader
  goes through this: `/dashboard`, the monitoring page and the agent context
  used to read the WHOLE table (6.75M rows on 2026-11-07) to pick the newest
  row per server.
  """
  @spec recent_query(pos_integer()) :: Ash.Query.t()
  def recent_query(minutes \\ @recent_minutes) do
    cutoff = DateTime.shift(DateTime.utc_now(), minute: -minutes)
    Ash.Query.filter(Metric, recorded_at >= ^cutoff)
  end

  @doc """
  Returns a map of latest metric values for a given server.
  """
  def latest_for_server(server_id) do
    server_metrics =
      recent_query()
      |> Ash.Query.filter(server_id == ^server_id)
      |> Ash.read!(authorize?: false)

    %{
      cpu: latest_value(server_metrics, :cpu),
      memory: latest_value(server_metrics, :memory),
      disk: latest_value(server_metrics, :disk),
      network: latest_value(server_metrics, :network)
    }
  end

  @doc """
  Returns the last N minutes of metrics for a server, grouped by type.
  """
  def history_for_server(server_id, minutes \\ 60) do
    cutoff = DateTime.shift(DateTime.utc_now(), minute: -minutes)

    Metric
    |> Ash.Query.filter(server_id == ^server_id and recorded_at >= ^cutoff)
    |> Ash.Query.sort(recorded_at: :desc)
    |> Ash.read!(authorize?: false)
  end

  @doc """
  Enriches a list of servers with cpu_percent, memory_percent, disk_percent, and vms_count.
  """
  def enrich_servers(servers, metrics, vms \\ []) do
    server_metrics = Enum.group_by(metrics, & &1.server_id)
    vm_counts = Enum.frequencies_by(vms, & &1.server_id)

    Enum.map(servers, fn server ->
      mets = Map.get(server_metrics, server.id, [])

      server
      |> Map.put(:cpu_percent, latest_value(mets, :cpu))
      |> Map.put(:memory_percent, latest_value(mets, :memory))
      |> Map.put(:disk_percent, latest_value(mets, :disk))
      |> Map.put(:vms_count, Map.get(vm_counts, server.id, 0))
    end)
  end

  defp latest_value(metrics, type) do
    metrics
    |> Enum.filter(&(&1.metric_type == type))
    |> Enum.sort_by(& &1.recorded_at, {:desc, DateTime})
    |> List.first()
    |> then(fn
      nil -> 0.0
      m -> m.value
    end)
  end
end
