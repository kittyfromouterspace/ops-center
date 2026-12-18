defmodule OpsCenter.LogAnalysis.DiagnosticFormat do
  @moduledoc """
  Formats a `Domain.LogFinding` into a structured, agent-actionable document.

  The output is designed so that a coding agent (or human operator) can:
  1. Understand what went wrong
  2. See the evidence
  3. Understand the surrounding state
  4. Know the likely cause
  5. Have a concrete remediation path

  The formatted text is stored in `LogFinding.agent_context`.
  """

  alias OpsCenter.Agent.ContractContext
  alias OpsCenter.Agent.Memory.Retriever
  alias OpsCenter.Domain.LogFinding

  @doc "Format a LogFinding into agent-actionable text."
  @spec format(LogFinding.t()) :: String.t()
  def format(%LogFinding{} = finding) do
    context = finding.stack_context || %{}
    evidence_raw = finding.evidence || %{}
    evidence = Map.get(evidence_raw, "entries", [])
    metadata = finding.metadata || %{}

    sections = [
      ContractContext.for_log_finding(),
      problem_section(finding),
      evidence_section(evidence),
      stack_context_section(context),
      retrieved_memory_section(finding),
      likely_cause_section(finding, context, metadata),
      suggested_fix_section(finding, metadata)
    ]

    sections
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp problem_section(%LogFinding{message: message, rule_name: rule, severity: severity}) do
    "## Problem\n#{format_severity(severity)}: #{message}\nRule: #{rule}"
  end

  defp evidence_section([]), do: "## Evidence\nNo log evidence available."

  defp evidence_section(entries) do
    lines =
      entries
      |> Enum.take(10)
      |> Enum.map(fn entry ->
        time = entry["_time"] || "?"
        level = entry["level"] || "?"
        service = entry["service"] || entry["app_name"] || "?"
        msg = truncate(entry["_msg"] || "", 300)

        "[#{time}] [#{level}] [#{service}] #{msg}"
      end)

    header = "## Evidence (#{length(entries)} entries, showing first #{min(length(entries), 10)})"
    header <> "\n" <> Enum.join(lines, "\n")
  end

  defp stack_context_section(%{} = ctx) when map_size(ctx) == 0, do: nil

  defp stack_context_section(ctx) do
    lines =
      []
      |> maybe_add(ctx, "scope", &format_scope/1)
      |> maybe_add(ctx, "project", &format_project/1)
      |> maybe_add(ctx, "servers", &format_servers/1)
      |> maybe_add(ctx, "alerts", &format_alerts/1)
      |> maybe_add(ctx, "recent_deploys", &format_deploys/1)
      |> maybe_add(ctx, "db_status", &format_db/1)
      |> maybe_add(ctx, "surrounding_logs", &format_surrounding/1)

    if lines == [] do
      nil
    else
      "## Stack Context\n" <> Enum.join(lines, "\n")
    end
  end

  defp retrieved_memory_section(finding) do
    case Retriever.for_log_finding(finding) do
      %{formatted: formatted} when is_binary(formatted) and formatted != "" -> formatted
      _ -> nil
    end
  end

  defp likely_cause_section(%LogFinding{rule_name: :cron_not_run}, ctx, meta) do
    cause = infer_cron_cause(ctx, meta)
    "## Likely Cause\n#{cause}"
  end

  defp likely_cause_section(%LogFinding{rule_name: :error_rate_spike}, ctx, meta) do
    cause = infer_spike_cause(ctx, meta)
    "## Likely Cause\n#{cause}"
  end

  defp likely_cause_section(%LogFinding{rule_name: :repeated_identical_errors}, _ctx, meta) do
    pattern = Map.get(meta, "error_pattern", "unknown error")

    "## Likely Cause\nThe same error is repeating: `#{truncate(pattern, 150)}`. This indicates a stuck state rather than a transient failure — the system keeps retrying the same failing operation."
  end

  defp likely_cause_section(%LogFinding{rule_name: :connection_failure}, _ctx, _meta) do
    "## Likely Cause\nA service is failing to connect to another service or resource. Common causes: the target service is down, network/firewall rules changed, connection pool exhaustion, or DNS resolution failure."
  end

  defp likely_cause_section(%LogFinding{message: message}, _ctx, _meta) do
    "## Likely Cause\n#{message}"
  end

  defp suggested_fix_section(%LogFinding{rule_name: :cron_not_run} = finding, meta) do
    scope = finding.scope_key || "unknown"
    cron_name = Map.get(meta, "cron_name", "unknown")
    error = Map.get(meta, "error_message", "")

    fix =
      "In the #{scope} codebase, locate the cron job `#{cron_name}` and investigate why it failed.\n" <>
        case error do
          "" ->
            "Check the application logs around the time of failure for stack traces or context."

          e ->
            "The reported error was: `#{truncate(e, 200)}`. Address this error in the cron job implementation."
        end

    "## Suggested Fix\n#{fix}"
  end

  defp suggested_fix_section(%LogFinding{rule_name: :error_rate_spike} = finding, _meta) do
    scope = finding.scope_key || "unknown"

    "## Suggested Fix\n" <>
      "Investigate the recent changes to #{scope}. Check:\n" <>
      "- Recent deployments (new code may have introduced a bug)\n" <>
      "- Infrastructure changes (config, env vars, resource limits)\n" <>
      "- Upstream dependency health (DB, external APIs)"
  end

  defp suggested_fix_section(%LogFinding{rule_name: :repeated_identical_errors} = finding, meta) do
    scope = finding.scope_key || "unknown"
    pattern = Map.get(meta, "error_pattern", "")

    "## Suggested Fix\n" <>
      "In #{scope}, search the codebase for the error message `#{truncate(pattern, 100)}` to find the source. " <>
      "Repeated identical errors indicate a persistent condition, not a transient failure. " <>
      "The fix is likely in the code path that generates this error."
  end

  defp suggested_fix_section(%LogFinding{rule_name: :connection_failure} = finding, _meta) do
    scope = finding.scope_key || "unknown"

    "## Suggested Fix\n" <>
      "For #{scope}, check:\n" <>
      "- Is the target service running and healthy?\n" <>
      "- Are connection pool settings appropriate?\n" <>
      "- Have any network/firewall rules changed recently?\n" <>
      "- Is DNS resolving correctly?"
  end

  defp suggested_fix_section(_finding, _meta), do: nil

  defp infer_cron_cause(ctx, meta) do
    error = Map.get(meta, "error_message", "")

    cond do
      error =~ "connection" or error =~ "pool" ->
        "The cron job failed due to a database connection issue. " <>
          db_context(ctx)

      error =~ "timeout" ->
        "The cron job timed out. This may indicate the operation is taking too long or a downstream dependency is slow."

      error =~ "not found" or error =~ "missing" ->
        "The cron job references a resource that does not exist. A recent deploy may have changed the expected data or configuration."

      true ->
        "The cron job failed with: `#{truncate(error, 150)}`. Check the application logs for the full stack trace."
    end
  end

  defp infer_spike_cause(ctx, meta) do
    deploys = Map.get(ctx, "recent_deploys", [])

    if deploys == [] do
      baseline = Map.get(meta, "baseline", "unknown")
      current = Map.get(meta, "current_rate", "unknown")

      "Error rate jumped from baseline #{baseline}/min to #{current}/min without a recent deploy. Check for infrastructure changes or external dependency issues."
    else
      %{started_at: started_at} = hd(deploys)

      "Error rate spike correlates with a recent deployment (started #{started_at}). The new code may have introduced a regression."
    end
  end

  defp db_context(%{db_status: %{leader_present: true, replication_lag_ms: lag}}) do
    "Database is healthy (leader present, replication lag: #{lag}ms). The issue may be connection pool exhaustion."
  end

  defp db_context(%{db_status: %{leader_present: false}}) do
    "Database has no leader — this is likely causing the cron failure."
  end

  defp db_context(_), do: "Check database connectivity and connection pool settings."

  defp format_severity(:critical), do: "CRITICAL"
  defp format_severity(:warning), do: "WARNING"
  defp format_severity(:info), do: "INFO"
  defp format_severity(s), do: String.upcase(to_string(s))

  defp format_scope(scope) when is_binary(scope), do: "- Scope: #{scope}"
  defp format_scope(_), do: nil

  defp format_project(nil), do: nil

  defp format_project(%{name: name, slug: slug, desired_version: version, paused: paused}) do
    "- Service: #{name} (#{slug}), version: #{version || "unknown"}, paused: #{paused || false}"
  end

  defp format_servers([]), do: nil

  defp format_servers(servers) do
    items =
      Enum.map(servers, fn s ->
        "- #{s.server}: #{s.health} (version: #{s.observed_version || "unknown"})"
      end)

    "- Servers:\n" <> Enum.join(items, "\n")
  end

  defp format_alerts([]), do: "- Active alerts: none"

  defp format_alerts(alerts) do
    items =
      Enum.map(alerts, fn a ->
        "- [#{a.severity}] #{a.type}: #{truncate(a.message, 80)}"
      end)

    "- Active alerts (#{length(alerts)}):\n" <> Enum.join(items, "\n")
  end

  defp format_deploys([]), do: "- Recent deploys: none"

  defp format_deploys(deploys) do
    items =
      Enum.map(deploys, fn d ->
        "- #{d.target_version || "?"}: #{d.phase || d.outcome || "unknown"} (#{format_time(d.started_at)})"
      end)

    "- Recent deploys:\n" <> Enum.join(items, "\n")
  end

  defp format_db(:unknown), do: "- DB: status unknown"

  defp format_db(%{leader_present: leader, replication_lag_ms: lag}),
    do: "- DB: leader=#{leader}, replication lag=#{lag}ms"

  defp format_db(_), do: nil

  defp format_surrounding([]), do: nil

  defp format_surrounding(logs) do
    items =
      logs
      |> Enum.take(5)
      |> Enum.map(fn l ->
        "- [#{l.level}] #{truncate(l.message, 100)}"
      end)

    "- Surrounding errors (#{length(logs)}):\n" <> Enum.join(items, "\n")
  end

  # B-1647: `stack_context` is stored as JSONB, so a finding read back from the
  # DB carries STRING keys all the way down, while ContextBuilder builds (and
  # every `format_*/1` reads) ATOM keys. `a.severity` on a reloaded alert map
  # raised KeyError inside Scanner.persist_finding/2 — logged as
  # "RepeatedIdenticalErrors crashed: key :severity not found" every 5 min, so
  # the rule never produced a finding. Normalise nested keys back to atoms here
  # (existing atoms only — never mint atoms from stored data).
  defp maybe_add(lines, ctx, key, formatter) do
    case Map.get(ctx, key) || Map.get(ctx, atom_key(key)) do
      nil -> lines
      value -> lines ++ [formatter.(atomize_keys(value))]
    end
  end

  @doc false
  def atomize_keys(%{__struct__: _} = struct), do: struct

  def atomize_keys(%{} = map), do: Map.new(map, fn {k, v} -> {atom_key(k), atomize_keys(v)} end)

  def atomize_keys(list) when is_list(list), do: Enum.map(list, &atomize_keys/1)
  def atomize_keys(other), do: other

  defp atom_key(k) when is_binary(k) do
    String.to_existing_atom(k)
  rescue
    ArgumentError -> k
  end

  defp atom_key(k), do: k

  defp format_time(nil), do: "?"
  defp format_time(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")
  # A reloaded context carries ISO-8601 strings, not DateTimes.
  defp format_time(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> format_time(dt)
      _ -> iso
    end
  end

  defp format_time(other), do: to_string(other)

  defp truncate(nil, _len), do: ""

  defp truncate(str, len) when is_binary(str) and byte_size(str) > len, do: String.slice(str, 0, len) <> "..."

  defp truncate(str, _len), do: str
end
