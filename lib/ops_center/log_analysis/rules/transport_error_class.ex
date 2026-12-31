defmodule OpsCenter.LogAnalysis.Rules.TransportErrorClass do
  @moduledoc """
  B-2491: classify transport / OS errors by REASON, per service, warning level
  included — and record which replicas (hosts) saw them.

  ## Why

  On 2026-11-04 third_app had resolved NO hostname for 3 days 19
  hours (B-2497: a guest resolv.conf the app user could not read). Every Req
  call logged `%Req.TransportError{reason: :nxdomain}` — at level **warning**,
  because the app treated it as a retryable fetch failure. Every other log rule
  matches `level:error` only, so the outage produced no finding, no signal and
  no situation.

  The other rules answer "is this service noisy". This one answers "what is
  failing underneath, and on how many replicas": one finding per (service,
  error class), carrying the distinct hosts, so the correlator's
  `shared_symptom` rule can see "every replica of X gets nxdomain" or "two
  projects hit ENOSPC on the same host".

  ## Classes

  `nxdomain`, `econnrefused`, `econnreset`, `ehostunreach`, `etimedout`,
  `enospc`, `eacces`, `closed`, `gateway_timeout` (an upstream answering 502 /
  503 / 504) — read from an Erlang transport reason
  (`reason: :nxdomain`) or the OS message (`No space left on device`,
  `Permission denied`, …). An unclassifiable line is ignored rather than
  bucketed as "other": a class is only useful if two failures sharing it share
  a cause.

  Fires at 2 matching lines per (service, class) in the 15-minute window —
  low on purpose, because a periodic job failing every 10 minutes (third_app's model
  refresh) logs only a few lines per window. Severity :critical at 100.
  """

  use OpsCenter.LogAnalysis.Rule

  alias OpsCenter.LogAnalysis.Finding

  @min_lines 2
  @critical_lines 100

  @classes [
    {"nxdomain", ~r/\bnxdomain\b/i},
    {"econnrefused", ~r/\beconnrefused\b|connection refused/i},
    {"econnreset", ~r/\beconnreset\b|connection reset by peer/i},
    {"ehostunreach", ~r/\behostunreach\b|no route to host/i},
    {"etimedout", ~r/\betimedout\b|reason: :timeout\b/i},
    {"enospc", ~r/\benospc\b|no space left on device/i},
    {"eacces", ~r/\beacces\b|permission denied/i},
    {"closed", ~r/reason: :closed\b/i},
    # 2026-11-05 region-a object storage: "Server returned non-2xx status code: 504
    # Gateway Timeout" / <Code>GatewayTimeout</Code> on every example_app node.
    {"gateway_timeout",
     ~r/\b50[234] (gateway time-?out|bad gateway|service unavailable)|gatewaytimeout|did not respond in time/i}
  ]

  def classes, do: Enum.map(@classes, &elem(&1, 0))

  @impl true
  def rule_name, do: :transport_error_class

  @impl true
  def query do
    ~s{(level:error OR level:warning) AND (_msg:~"(?i)nxdomain|econnrefused|connection refused|econnreset|ehostunreach|no route to host|etimedout|reason: :timeout|enospc|no space left on device|eacces|permission denied|reason: :closed|gateway time-?out|bad gateway|service unavailable|gatewaytimeout|did not respond in time")}
  end

  @impl true
  def time_range, do: "15m"

  @impl true
  def limit, do: 1000

  # Scopes are `<service>/<class>` (the `/` lets Attribution read the project
  # from the scope, like `<project>/<package>` on dep alerts); a scan covers every class of every service
  # it saw lines for, so a class that stopped while the service keeps logging
  # other transport errors resolves even when the result page was full. (A
  # service that went fully quiet resolves through the scanner's complete-scan
  # coverage, B-84.)
  @impl true
  def scopes(entries) do
    entries
    |> Enum.map(&service/1)
    |> Enum.uniq()
    |> Enum.flat_map(fn svc -> Enum.map(classes(), &"#{svc}/#{&1}") end)
  end

  @impl true
  def detect(entries) do
    entries
    |> Enum.flat_map(fn e ->
      case classify(e["_msg"]) do
        nil -> []
        class -> [{service(e), class, e}]
      end
    end)
    |> Enum.group_by(fn {svc, class, _} -> {svc, class} end, fn {_, _, e} -> e end)
    |> Enum.flat_map(fn {{svc, class}, lines} ->
      count = length(lines)

      if count >= @min_lines do
        hosts = distinct_hosts(lines)

        levels = lines |> Enum.map(& &1["level"]) |> Enum.reject(&is_nil/1) |> Enum.frequencies()

        [
          %Finding{
            rule_name: :transport_error_class,
            scope_key: "#{svc}/#{class}",
            severity: if(count >= @critical_lines, do: :critical, else: :warning),
            message:
              "#{svc}: #{count} `#{class}` transport error(s) in 15m on #{length(hosts)} replica(s)" <>
                if(levels["warning"] && !levels["error"], do: " (logged as warnings)", else: ""),
            evidence: Enum.take(lines, 10),
            metadata: %{
              "error_class" => class,
              "service" => svc,
              "count" => count,
              "hosts" => hosts,
              "replicas" => length(hosts),
              "levels" => levels
            }
          }
        ]
      else
        []
      end
    end)
  end

  @doc """
  One host per replica. Every app line reaches VictoriaLogs twice, once from
  the app's own shipper (`host: "<node>@<ip>"`) and once via the host's syslog
  (`host: "<ip>"`), so hosts are deduplicated by IP, preferring the node form.
  """
  @spec distinct_hosts([map()]) :: [String.t()]
  def distinct_hosts(lines) do
    lines
    # B-2624: host syslog carries `hostname` (a compute host), not `host`.
    |> Enum.map(&(&1["host"] || &1["node"] || &1["hostname"]))
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.group_by(&(&1 |> String.split("@") |> List.last()))
    |> Enum.map(fn {_ip, forms} -> Enum.find(forms, &String.contains?(&1, "@")) || hd(forms) end)
    |> Enum.sort()
  end

  @doc "The error class of a log message, or nil (pure)."
  @spec classify(String.t() | nil) :: String.t() | nil
  def classify(msg) when is_binary(msg) do
    Enum.find_value(@classes, fn {class, re} -> if Regex.match?(re, msg), do: class end)
  end

  def classify(_), do: nil

  @impl true
  def runbook_path, do: "transport-error-class.md"

  @impl true
  def description,
    do:
      "Classifies transport/OS errors (nxdomain, econnrefused, ENOSPC, ...) per service and replica, warning level included"

  defp service(entry), do: entry["service"] || entry["app_name"] || "unknown"
end
