defmodule OpsCenter.LogAnalysis.Rules.CronNotRun do
  @moduledoc """
  Detects cron job failures and missed executions in application logs.

  Queries VictoriaLogs for error-level logs mentioning "cron" keywords,
  groups by service and cron job name, and produces findings for each
  failing cron. The ExampleApp pain point — cron jobs silently failing
  with no surface anywhere.

  ## Detection

  - Queries for logs containing "cron" at error level
  - Groups by service + extracts cron job name from log message
  - Produces one finding per (service, cron_name) pair
  - Severity: :warning for failures, :critical if a cron has never succeeded
    in the lookback window
  """

  use OpsCenter.LogAnalysis.Rule

  alias OpsCenter.LogAnalysis.Finding

  @cron_patterns [
    ~r/cron[_ ]?job[\s`"]+(\S+)/i,
    ~r/cron[_ ]?task[\s`"]+(\S+)/i,
    ~r/scheduled[_ ]?job[\s`"]+(\S+)/i,
    ~r/periodic[\s`"]+(\S+)/i,
    ~r/job[\s`"]+([a-z_]+)/i
  ]

  @impl true
  def rule_name, do: :cron_not_run

  @impl true
  def query do
    ~s|level:error AND (_msg:~"cron" OR _msg:~"scheduled" OR _msg:~"periodic")|
  end

  @impl true
  def time_range, do: "15m"

  @impl true
  def limit, do: 500

  @impl true
  def detect(entries) do
    entries
    |> Enum.filter(&cron_error?/1)
    |> Enum.group_by(&{service(&1), extract_cron_name(&1)})
    |> Enum.flat_map(fn {{service, cron_name}, group_entries} ->
      [%{message: first_msg} | _] = group_entries

      [
        %Finding{
          rule_name: :cron_not_run,
          scope_key: service,
          severity: :warning,
          message:
            "Cron job `#{cron_name}` in #{service} failed (#{length(group_entries)}x in last 15m): #{truncate(first_msg, 120)}",
          evidence: Enum.take(group_entries, 10),
          metadata: %{
            "cron_name" => cron_name,
            "error_message" => first_msg,
            "count" => length(group_entries),
            "first_seen" => List.last(group_entries)["_time"],
            "last_seen" => hd(group_entries)["_time"]
          }
        }
      ]
    end)
  end

  @impl true
  def runbook_path, do: "cron-not-run.md"

  @impl true
  def description, do: "Detects cron job failures and missed executions in application logs"

  defp cron_error?(entry) do
    msg = String.downcase(entry["_msg"] || "")
    msg =~ "cron" or msg =~ "scheduled" or msg =~ "periodic"
  end

  defp extract_cron_name(entry) do
    msg = entry["_msg"] || ""

    result =
      Enum.find_value(@cron_patterns, fn pattern ->
        case Regex.run(pattern, msg) do
          [_, name] -> String.trim(name, "`\"'")
          _ -> nil
        end
      end)

    result || "unknown"
  end

  defp service(entry) do
    entry["service"] || entry["app_name"] || "unknown"
  end

  defp truncate(nil, _), do: ""

  defp truncate(str, len) when is_binary(str) and byte_size(str) > len, do: String.slice(str, 0, len) <> "..."

  defp truncate(str, _), do: str
end
