defmodule OpsCenter.Monitoring.Rules.DiskHigh do
  @moduledoc """
  Alert 7 from the proposal: **Disk >95% on a host.**

  Imminent platform outage — no builds, no logs, no artifact storage.
  Unlike CPU 90% / memory 90% (which are causes, not symptoms), disk
  at 95% is itself a symptom because it guarantees imminent failure of
  every disk-dependent subsystem.

  ## Detection

  Query the latest `Metric` row per server where `metric_type == :disk`
  and `value > 95.0`. Uses the same telemetry stream as the dashboard
  but with a higher threshold — "no time to be polite."

  ## Scope

  Per-server. `scope_key` is the server name.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Metric
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  require Ash.Query

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Capacity."}

  @disk_threshold 95.0
  @stale_threshold_seconds 300

  @impl true
  def runbook_path, do: "disk-high.md"

  @impl true
  def slo_id, do: "F"

  @impl true
  def remediation_hint do
    "Free space / GC immediately. Run artifact GC (mix opscenter.artifacts.gc), check build logs, " <>
      "and clear old VM images. If still >95% after cleanup, add disk or migrate VMs."
  end

  @impl true
  def evaluate do
    cutoff = DateTime.shift(DateTime.utc_now(), second: -@stale_threshold_seconds)

    with {:ok, servers} <- safe_read(Server),
         {:ok, metrics} <- breaching_disk_metrics(cutoff) do
      server_by_id = Map.new(servers, &{&1.id, &1})
      findings_from(metrics, server_by_id)
    else
      _ -> []
    end
  end

  @doc """
  Pure core: latest breaching metric per server → findings. Public for tests.
  """
  @spec findings_from([struct()], %{optional(term()) => struct()}) :: [Finding.t()]
  def findings_from(metrics, server_by_id) do
    metrics
    |> Enum.group_by(& &1.server_id)
    |> Enum.flat_map(fn {server_id, server_metrics} ->
      latest = Enum.max_by(server_metrics, & &1.recorded_at, DateTime)
      build_finding(server_id, latest, server_by_id)
    end)
  end

  # B-447: filtering must live in the query. This rule used to
  # `safe_read(Metric)` — an unbounded full read of the metrics table
  # (1.24M rows) into the BEAM every tick, which blew the per-rule budget
  # and, before that budget existed, hung MonitoringTick outright and
  # silenced ALL alerting for a week.
  defp breaching_disk_metrics(cutoff) do
    Metric
    |> Ash.Query.filter(metric_type == :disk and recorded_at > ^cutoff and value > @disk_threshold)
    |> Ash.read(authorize?: false)
  rescue
    e ->
      require Logger

      Logger.warning("#{__MODULE__}.breaching_disk_metrics failed: #{Exception.message(e)}")
      {:error, :read_failed}
  catch
    kind, reason ->
      require Logger

      Logger.warning("#{__MODULE__}.breaching_disk_metrics threw #{kind}: #{inspect(reason)}")
      {:error, :read_failed}
  end

  defp build_finding(server_id, metric, server_by_id) do
    server = Map.get(server_by_id, server_id)
    server_name = (server && server.name) || "unknown-#{server_id}"

    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: server_name,
        severity: :critical,
        message: "Disk at #{Float.round(metric.value, 1)}% on #{server_name} (threshold: #{@disk_threshold}%)",
        metadata: %{
          "server" => server_name,
          "disk_percent" => metric.value,
          "recorded_at" => metric.recorded_at && DateTime.to_iso8601(metric.recorded_at)
        }
      }
    ]
  end
end
