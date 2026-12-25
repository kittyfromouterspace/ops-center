defmodule OpsCenter.LogAnalysis.Rules.ErrorRateSpike do
  @moduledoc """
  Detects abnormal error rate increases per service.

  Counts error-level logs per service in the last 5 minutes, compares
  against a simple baseline (errors in the prior 25-minute window).
  A spike is defined as >5x the baseline rate with a minimum threshold
  of 10 errors in 5 minutes.

  ## Detection

  - Queries error logs grouped by service
  - Compares current 5m rate to prior 25m baseline
  - Fires when current > 5x baseline AND current > 10 errors
  - Severity: :critical at >= 10 errors/min (50 in the window), :warning otherwise
  - B-64: the minimum count and the multiplier can differ per environment
    (`EnvironmentPolicy`, keys `:error_rate_min_count`,
    `:error_rate_spike_multiplier`); a test environment's spike never pages

  Rates are per MINUTE: the 5-minute count / 5 against the 25-minute baseline
  / 25. Until 2026-10-20 the message printed the 5-minute count as "/min"
  (5x too high), and every event counted twice: the log pipeline ships each
  line under the node-name tag AND the bare-IP tag, so entries are deduped
  on time + service + message first (B-2181).
  """

  use OpsCenter.LogAnalysis.Rule

  alias OpsCenter.LogAnalysis.Finding
  alias OpsCenter.LogAnalysis.Rules.TransportErrorClass
  alias OpsCenter.Monitoring.EnvironmentPolicy

  @spike_multiplier 5.0
  @min_error_count 10
  @critical_per_min 10
  @window_min 5
  @baseline_min 25

  @impl true
  def rule_name, do: :error_rate_spike

  @impl true
  def query do
    "level:error"
  end

  @impl true
  def time_range, do: "30m"

  @impl true
  def limit, do: 1000

  @impl true
  def detect(entries) do
    now = DateTime.utc_now()
    five_minutes_ago = DateTime.shift(now, minute: -5)

    {recent, baseline} =
      entries
      |> Enum.uniq_by(&{&1["_time"], &1["service"] || &1["app_name"], &1["_msg"]})
      |> Enum.split_with(fn entry ->
        case parse_time(entry["_time"]) do
          %DateTime{} = t -> DateTime.compare(t, five_minutes_ago) in [:gt, :eq]
          _ -> false
        end
      end)

    recent_by_service = group_by_service(recent)
    baseline_by_service = group_by_service(baseline)

    Enum.flat_map(recent_by_service, fn {service, service_entries} ->
      count = length(service_entries)
      # B-64: per-environment thresholds (EnvironmentPolicy); the constants
      # unless configured.
      min_count =
        EnvironmentPolicy.threshold_for_slug(:error_rate_min_count, service, @min_error_count)

      multiplier =
        EnvironmentPolicy.threshold_for_slug(
          :error_rate_spike_multiplier,
          service,
          @spike_multiplier
        )

      if count >= min_count do
        # A service with NO errors in the baseline window is the purest spike;
        # a `0` default here raised `length(0)` ("not a list") and crashed the
        # rule on exactly that case (2026-09-30).
        baseline_count = baseline_by_service |> Map.get(service, []) |> length()
        baseline_rate = max(baseline_count / @baseline_min, 0.1)
        current_rate = count / @window_min
        ratio = current_rate / baseline_rate

        if ratio >= multiplier do
          severity = if current_rate >= @critical_per_min, do: :critical, else: :warning

          [
            %Finding{
              rule_name: :error_rate_spike,
              scope_key: service,
              severity: severity,
              message:
                "#{service} error rate spiked to #{Float.round(current_rate, 1)}/min (#{Float.round(ratio, 1)}x baseline of #{Float.round(baseline_rate, 1)}/min)",
              evidence: Enum.take(service_entries, 10),
              metadata: %{
                "current_rate" => Float.round(current_rate, 1),
                "baseline" => Float.round(baseline_rate, 1),
                "ratio" => Float.round(ratio, 1),
                "count" => count,
                "window" => "5m",
                # B-2618: the replicas the spike came from, so the correlator
                # names their servers instead of every host the project runs on.
                "hosts" => TransportErrorClass.distinct_hosts(service_entries)
              }
            }
          ]
        else
          []
        end
      else
        []
      end
    end)
  end

  @impl true
  def runbook_path, do: "error-rate-spike.md"

  @impl true
  def description, do: "Detects abnormal error rate increases per service"

  defp group_by_service(entries) do
    Enum.group_by(entries, fn entry ->
      entry["service"] || entry["app_name"] || "unknown"
    end)
  end

  defp parse_time(nil), do: nil

  defp parse_time(time_str) when is_binary(time_str) do
    case DateTime.from_iso8601(time_str) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_time(_), do: nil
end
