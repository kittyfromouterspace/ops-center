defmodule OpsCenter.LogAnalysis.Rules.ConnectionFailure do
  @moduledoc """
  Detects connection failures between services (connection refused, timeout).

  Queries for error-level logs containing connection-related keywords,
  groups by service, and produces findings for services experiencing
  connection issues.

  ## Detection

  - Queries for logs mentioning connection/timeout/refused/econnrefused
  - Groups by service
  - Fires when >5 connection errors in 5 minutes
  - Severity: :critical if >20, :warning otherwise
  """

  use OpsCenter.LogAnalysis.Rule

  alias OpsCenter.LogAnalysis.Finding
  alias OpsCenter.LogAnalysis.Rules.TransportErrorClass

  @min_errors 5
  @critical_threshold 20

  @impl true
  def rule_name, do: :connection_failure

  @impl true
  def query do
    ~s|level:error AND (_msg:~"connection" OR _msg:~"timeout" OR _msg:~"refused" OR _msg:~"econnrefused" OR _msg:~"pool")|
  end

  @impl true
  def time_range, do: "5m"

  @impl true
  def limit, do: 300

  @impl true
  def detect(entries) do
    entries
    |> Enum.filter(&connection_error?/1)
    |> Enum.group_by(fn entry ->
      entry["service"] || entry["app_name"] || "unknown"
    end)
    |> Enum.flat_map(fn {service, group_entries} ->
      count = length(group_entries)

      if count >= @min_errors do
        severity = if count >= @critical_threshold, do: :critical, else: :warning

        [
          %Finding{
            rule_name: :connection_failure,
            scope_key: service,
            severity: severity,
            message: "#{service} experiencing connection failures (#{count} in last 5m)",
            evidence: Enum.take(group_entries, 10),
            metadata: %{
              "count" => count,
              "error_types" => extract_error_types(group_entries),
              # B-2618: the replicas the failures came from.
              "hosts" => TransportErrorClass.distinct_hosts(group_entries)
            }
          }
        ]
      else
        []
      end
    end)
  end

  @impl true
  def runbook_path, do: "connection-failure.md"

  @impl true
  def description, do: "Detects connection failures (refused, timeout) between services"

  defp connection_error?(entry) do
    msg = String.downcase(entry["_msg"] || "")

    msg =~ "connection" or msg =~ "timeout" or msg =~ "refused" or
      msg =~ "econnrefused" or msg =~ "pool" or msg =~ "connect"
  end

  defp extract_error_types(entries) do
    entries
    |> Enum.flat_map(fn entry ->
      msg = String.downcase(entry["_msg"] || "")
      types = []

      types =
        if msg =~ "refused" or msg =~ "econnrefused",
          do: ["connection_refused" | types],
          else: types

      types = if msg =~ "timeout", do: ["timeout" | types], else: types
      types = if msg =~ "pool", do: ["pool_exhaustion" | types], else: types
      types
    end)
    |> Enum.uniq()
  end
end
