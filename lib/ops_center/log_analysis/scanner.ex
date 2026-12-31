defmodule OpsCenter.LogAnalysis.Scanner do
  @moduledoc """
  Periodic log analysis scanner (Oban worker, every 5 minutes).

  Runs each registered `LogAnalysis.Rule` against VictoriaLogs:
  1. Fetches logs using the rule's LogsQL query
  2. Runs the rule's detection function
  3. For each finding, builds stack context via `ContextBuilder`
  4. Formats agent-actionable output via `DiagnosticFormat`
  5. Persists to `Domain.LogFinding`
  6. Critical findings → `AlertManager.submit_findings/1`
  7. Resolves stale findings whose patterns are no longer detected
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.Insight.Signals
  alias OpsCenter.LogAnalysis.ContextBuilder
  alias OpsCenter.LogAnalysis.DiagnosticFormat
  alias OpsCenter.LogAnalysis.Registry
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.AlertManager
  alias OpsCenter.Monitoring.Attribution
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.VictoriaLogs.Client, as: VictoriaLogs

  require Ash.Query
  require Logger

  @impl Oban.Worker
  def perform(_job) do
    if victoria_logs().healthy?() do
      run_all_rules()
    else
      Logger.debug("LogAnalysis.Scanner: VictoriaLogs unreachable, skipping")
      :ok
    end
  end

  # B-1465 (MON-01): the VictoriaLogs client is injectable so tests can drive
  # success, failure and partial-peer scenarios without a live cluster.
  defp victoria_logs do
    Application.get_env(:ops_center, :victoria_logs_client, VictoriaLogs)
  end

  @doc """
  Run every rule and resolve stale findings.

  Returns `:ok`. A rule's run reports its COVERAGE separately from its
  detections (same shape B-1071 gave the alerting side). A failed query, a
  crashed detector or a partial peer result is a coverage gap, never an
  all-clear.

  Two kinds of coverage (B-84):

    * a **complete** scan — every peer answered and the result was not cut at
      the rule's limit — covers every scope of that rule. Rules query problem
      lines only, so a service whose problem is fixed returns no lines at
      all; that silence is the all-clear, and it is only trustworthy when the
      scan was complete;
    * a clean but **truncated** scan covers only the scopes it saw (B-1465):
      a scope missing from a full page may simply have been cut off.
  """
  def run_all_rules(rules \\ Registry.rules()) do
    results = Enum.map(rules, &run_rule/1)

    # Coverage → resolution pairs: only a scan with NO VictoriaLogs errors
    # covers its scopes. Findings detected under a partial peer result are
    # still persisted (they are real), but nothing resolves.
    covered_pairs =
      for {:ok, rule, covered, _persists, [], _complete?} <- results,
          scope <- MapSet.to_list(covered) do
        # Keyed on the rule's FINDING name, not the module: LogFinding rows
        # (and therefore resolution) speak {rule_name, scope_key}.
        {rule.rule_name(), scope}
      end

    # B-84: rules whose scan was complete cover ALL their scopes.
    complete_rules =
      for {:ok, rule, _covered, _persists, [], true} <- results, into: MapSet.new() do
        to_string(rule.rule_name())
      end

    # Every detected-or-attempted scope counts as "still active", including
    # those whose PERSIST failed — a failed write must not read as absence.
    persisted_keys =
      results
      |> Enum.flat_map(fn
        {:ok, _rule, _covered, persists, _errors, _complete?} -> persists
        {:error, _} -> []
      end)
      |> MapSet.new(fn
        {:ok, finding} -> {finding.rule_name, finding.scope_key}
        {:error, {rule_name, scope_key}, _reason} -> {rule_name, scope_key}
      end)

    resolve_stale(covered_pairs, complete_rules, persisted_keys)
    resolve_stale_alerts(results, persisted_keys)
    :ok
  end

  # B-2192: a critical finding escalates to an Alert through the out-of-band
  # `Monitoring.dispatch_findings/1`, which never resolves anything — so a
  # log rule's alert outlived its condition for ever (two error_rate_spike
  # alerts from 2026-10-13 were still active on 10-21, a day after the crash
  # loop behind one of them was fixed). Clear the alert with the same
  # coverage rule as the LogFinding: a scope a fully-successful scan of the
  # owning rule covered and did not re-detect.
  #
  # B-84: after a COMPLETE scan every alert of the rule that was not
  # re-detected clears, whether or not its service still logs anything.
  defp resolve_stale_alerts(results, persisted_keys) do
    for {:ok, rule, covered, _persists, [], complete?} <- results do
      still_active = scopes_of(persisted_keys, rule.rule_name())

      # Per rule: one rule's failure must not skip the others' resolution.
      try do
        if complete? do
          Monitoring.resolve_scoped_except(rule, still_active)
        else
          Monitoring.resolve_scoped(rule, MapSet.to_list(covered) -- still_active)
        end
      rescue
        e ->
          Logger.warning("LogAnalysis.Scanner: resolving #{inspect(rule)} alerts failed: #{Exception.message(e)}")
      end
    end

    :ok
  end

  defp scopes_of(persisted_keys, rule_name) do
    name = to_string(rule_name)
    for {rule, scope} <- persisted_keys, to_string(rule) == name, do: scope
  end

  # B-1465 (MON-01): a rule run reports its COVERAGE separately from its
  # detections. A failed query or a crashed detector is a coverage gap —
  # never an all-clear. A partial VictoriaLogs peer result (errors != [])
  # still persists real detections but covers nothing.
  defp run_rule(rule_module) do
    query = rule_module.query()
    time_range = rule_module.time_range()
    limit = rule_module.limit()

    case victoria_logs().query_cluster(query, start: time_range, limit: limit) do
      {:ok, entries, errors} ->
        # B-3229: coverage and findings must speak the SAME attributed scope
        # key, otherwise a scope that vanished can never be resolved.
        covered =
          entries
          |> rule_module.scopes()
          |> MapSet.new()
          |> MapSet.new(fn scope ->
            Attribution.resolve_log_scope(scope, entries).scope_key
          end)

        persists =
          entries
          |> rule_module.detect()
          |> Enum.map(&persist_finding(&1, rule_module))

        # B-84: complete = every peer answered AND the page was not full.
        complete? = errors == [] and length(entries) < limit

        {:ok, rule_module, covered, persists, errors, complete?}

      {:error, reason} ->
        Logger.warning("LogAnalysis.Scanner: #{inspect(rule_module)} query failed: #{inspect(reason)}")

        {:error, {:query_failed, reason}}
    end
  rescue
    e ->
      Logger.warning("LogAnalysis.Scanner: #{inspect(rule_module)} crashed: #{Exception.message(e)}")

      {:error, {:crashed, Exception.message(e)}}
  end

  defp persist_finding(la_finding, rule_module) do
    # B-3229: `kernel`, `sudo`, `blog_app` are process names, not owners. Resolve
    # the VM IP / node / host ident BEFORE persisting so routing, ownership and
    # the situation blast radius all agree on one scope_key.
    attributed =
      Attribution.resolve_log_scope(
        la_finding.scope_key,
        [la_finding.metadata | List.wrap(la_finding.evidence)]
      )

    scope = attributed.scope_key

    context =
      if attributed.project_id do
        ContextBuilder.build_context(scope, la_finding.evidence, la_finding.metadata)
      else
        ContextBuilder.build_host_context(scope, la_finding.evidence, la_finding.metadata)
      end

    params =
      %{
        rule_name: la_finding.rule_name,
        scope_key: scope,
        severity: la_finding.severity,
        message: la_finding.message,
        evidence: %{"entries" => Enum.take(la_finding.evidence, 10)},
        stack_context: context,
        metadata:
          la_finding.metadata
          |> Map.put("raw_scope", attributed.ident)
          |> then(fn meta ->
            if attributed.host, do: Map.put(meta, "host", attributed.host), else: meta
          end)
      }
      |> sanitize()
      |> Map.merge(%{
        project_id: attributed.project_id,
        category: OpsCenter.Monitoring.Category.for_alert_type(la_finding.rule_name)
      })

    case upsert_finding(params) do
      {:ok, finding} ->
        agent_context = finding |> DiagnosticFormat.format() |> sanitize()

        finding =
          Ash.update!(finding, %{agent_context: agent_context},
            action: :update,
            authorize?: false
          )

        if la_finding.severity == :critical do
          submit_alert(finding, rule_module)
        end

        {:ok, finding}

      {:error, reason} ->
        Logger.warning("LogAnalysis.Scanner: persist failed: #{inspect(reason)}")
        # B-1465: the failure carries the scope so resolution can tell
        # "still active, write failed" apart from "resolved by absence".
        {:error, {la_finding.rule_name, scope}, reason}
    end
  end

  @doc """
  Make a value safe for Postgres text/JSONB (pure). Log lines are arbitrary
  bytes — a binary payload, a truncated multi-byte character — and Postgres
  rejects invalid UTF-8 (22021) and NUL (`\\u0000`) in both. One such line in a
  finding's evidence crashed RepeatedIdenticalErrors / ConnectionFailure on
  every scan (2026-09-30), so the rule produced nothing. Invalid sequences
  become U+FFFD; NULs are dropped; map keys, lists and nested maps are walked.
  """
  @spec sanitize(term()) :: term()
  def sanitize(bin) when is_binary(bin), do: bin |> String.replace_invalid() |> String.replace(<<0>>, "")

  def sanitize(%{__struct__: _} = struct), do: struct

  def sanitize(%{} = map), do: Map.new(map, fn {k, v} -> {sanitize(k), sanitize(v)} end)
  def sanitize(list) when is_list(list), do: Enum.map(list, &sanitize/1)
  def sanitize(other), do: other

  # B-2479: a signal for a NEW finding only. A rescan that still matches updates
  # the open row in place and is not a new observation.
  defp emit_new_finding_signal({:ok, finding}) do
    slug = [finding.project_id] |> Signals.project_slugs() |> List.first()
    Signals.emit(Signals.log_finding(finding, slug))
  end

  defp emit_new_finding_signal(_), do: :ok

  defp upsert_finding(params) do
    case find_active(params.rule_name, params.scope_key) do
      nil ->
        params
        |> LogFinding.create(authorize?: false)
        |> tap(&emit_new_finding_signal/1)

      existing ->
        Ash.update(
          existing,
          Map.take(params, [:severity, :message, :evidence, :stack_context, :metadata]),
          action: :update,
          authorize?: false
        )
    end
  end

  defp find_active(rule_name, scope_key) do
    LogFinding
    |> Ash.Query.filter(rule_name == ^rule_name and scope_key == ^scope_key and status in [:new, :acknowledged])
    |> Ash.Query.limit(1)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [finding]} -> finding
      _ -> nil
    end
  end

  defp safe_hint(rule_module) do
    if function_exported?(rule_module, :remediation_hint, 0) do
      rule_module.remediation_hint()
    end
  rescue
    _ -> nil
  end

  defp submit_alert(finding, rule_module) do
    findings = [
      %Finding{
        rule_module: rule_module,
        scope_key: finding.scope_key,
        severity: finding.severity,
        message: finding.message,
        metadata: %{
          "log_finding_id" => finding.id,
          "rule_name" => finding.rule_name,
          # B-3223: never let a log-derived alert arrive with owner "none" and
          # no hint. The log rule declares its remediation; the scope decides
          # the owner (project → coder, host unit → gap with recovery, unknown
          # → named gap). An empty agent_context falls back to the rule hint.
          "remediation" => OpsCenter.Monitoring.Rule.remediation_metadata_for(rule_module, finding),
          "remediation_hint" => finding.agent_context || safe_hint(rule_module)
        }
      }
    ]

    AlertManager.submit_findings(findings)
  end

  # B-1465: resolve an active finding only when its {rule, scope} was covered
  # by a fully-successful scan of the OWNING rule this pass AND the rule did
  # not re-detect it. Everything else — uncovered scopes, failed queries,
  # crashed detectors, partial peers, failed persists — keeps the finding.
  #
  # B-84: a complete scan covers every scope of its rule, so a finding whose
  # service logs nothing any more resolves too.
  defp resolve_stale(covered_pairs, complete_rules, persisted_keys) do
    covered = MapSet.new(covered_pairs, fn {rule, scope} -> {to_string(rule), scope} end)
    persisted = MapSet.new(persisted_keys, fn {rule, scope} -> {to_string(rule), scope} end)

    LogFinding
    |> Ash.Query.filter(status in [:new, :acknowledged])
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, active} ->
        Enum.each(active, fn finding ->
          rule = to_string(finding.rule_name)
          key = {rule, finding.scope_key}
          covered? = MapSet.member?(complete_rules, rule) or MapSet.member?(covered, key)

          if covered? and not MapSet.member?(persisted, key) do
            Ash.update!(finding, %{}, action: :resolve, authorize?: false)
          end
        end)

      _ ->
        :ok
    end
  end
end
