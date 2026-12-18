defmodule OpsCenter.LogAnalysis.Rules.RepeatedIdenticalErrors do
  @moduledoc """
  Detects the same error message repeating — a stuck state indicator.

  Groups error logs by normalized message text. If the same message
  appears >10 times in 5 minutes, it indicates a persistent condition
  rather than a transient failure.

  ## Detection

  - Normalizes error messages by stripping timestamps, UUIDs, PIDs, IPs
  - Groups by (service, normalized_message)
  - Fires when count > 10 in 5 minutes
  - Severity: :warning
  """

  use OpsCenter.LogAnalysis.Rule

  alias OpsCenter.LogAnalysis.Finding
  alias OpsCenter.LogAnalysis.Rules.TransportErrorClass

  @min_repeats 10

  @impl true
  def rule_name, do: :repeated_identical_errors

  @impl true
  def query do
    "level:error"
  end

  @impl true
  def time_range, do: "5m"

  @impl true
  def limit, do: 500

  @impl true
  def detect(entries) do
    entries
    # B-049: exclude Meilisearch GET /health access logs — these are
    # routine health-check probes, not errors. The log pipeline
    # may misclassify ANSI-coloured INFO logs as errors.
    |> Enum.reject(fn entry ->
      service = entry["service"] || entry["app_name"] || ""
      msg = entry["_msg"] || ""
      String.contains?(service, "meilisearch") and String.contains?(msg, "GET /health")
    end)
    |> Enum.group_by(fn entry ->
      service = entry["service"] || entry["app_name"] || "unknown"
      msg = normalize_message(entry["_msg"] || "")
      {service, msg}
    end)
    |> Enum.flat_map(fn {{service, normalized_msg}, group_entries} ->
      count = length(group_entries)

      if count >= @min_repeats do
        original_msg = hd(group_entries)["_msg"] || ""

        [
          %Finding{
            rule_name: :repeated_identical_errors,
            scope_key: service,
            severity: :warning,
            message: "#{service} has repeated the same error #{count}x in 5m: #{truncate(original_msg, 100)}",
            evidence: Enum.take(group_entries, 10),
            metadata: %{
              "error_pattern" => original_msg,
              "normalized_pattern" => normalized_msg,
              "count" => count,
              # B-2618: the replicas the repeats came from.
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
  def runbook_path, do: "repeated-identical-errors.md"

  @impl true
  def description, do: "Detects the same error message repeating, indicating a stuck state"

  defp normalize_message(msg) do
    msg
    |> String.replace(~r/[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9{2}]/, "<TIME>")
    |> String.replace(~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i, "<UUID>")
    |> String.replace(~r/#PID<[\d.]+>/, "<PID>")
    |> String.replace(~r/#Reference<[\d.]+>/, "<REF>")
    |> String.replace(~r/\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}/, "<IP>")
    |> String.replace(~r/\d+/, "<N>")
    |> String.slice(0, 200)
  end

  # (nil clause removed: Elixir 1.20's type system proves truncate/2 only ever
  # receives binary messages, so the nil fallback was unreachable)
  defp truncate(str, len) when is_binary(str) and byte_size(str) > len, do: String.slice(str, 0, len) <> "..."

  defp truncate(str, _), do: str
end
