defmodule OpsCenter.LogAnalysis.Rule do
  @moduledoc """
  Behaviour every log analysis rule implements.

  A rule is a typed detector that:
  1. Declares a LogsQL query (`query/0`) to fetch relevant logs from VictoriaLogs
  2. Inspects the results and produces zero or more `LogAnalysis.Finding` structs (`detect/1`)
  3. Declares a runbook for operator guidance (`runbook_path/0`)

  Unlike `Monitoring.Rule` (which evaluates against system state), log analysis
  rules evaluate against log data from VictoriaLogs. They are diagnostic tools,
  not alert generators — though critical findings feed into the alert pipeline.

  ## Adding a new rule

  See `docs/playbook/09-log-analysis.md` for the full procedure.
  """

  alias OpsCenter.LogAnalysis.Finding
  alias OpsCenter.Monitoring.Attribution

  @doc "LogsQL query to run against VictoriaLogs. Use time placeholders if needed."
  @callback query() :: String.t()

  @doc "Inspect log entries and return findings. Return [] for no detection."
  @callback detect(entries :: [map()]) :: [Finding.t()]

  @doc "Path to a runbook under infrastructure/runbooks/."
  @callback runbook_path() :: String.t()

  @doc "Human-readable description of what this rule detects."
  @callback description() :: String.t()

  @doc ~s{Time range for the LogsQL query (e.g., "5m", "1h"). Default: 5m.}
  @callback time_range() :: String.t()

  @doc "Maximum log entries to fetch. Default: 200."
  @callback limit() :: pos_integer()

  @doc """
  The scopes a scan of these entries covered (B-1465, "observation with
  coverage"). Resolution of a rule's stale findings is keyed on coverage, not
  on detection: only a scope covered by a fully-successful scan of that rule
  may have its stale findings resolved. A failed query or a partial peer
  result is a coverage gap, never an all-clear.

  Default: the `service` / `app_name` field of each entry, matching how every
  current rule derives `scope_key`.
  """
  @callback scopes(entries :: [map()]) :: [String.t()]

  @doc """
  The atom this rule stamps on its findings as `rule_name` (B-1465: coverage
  in the scanner is keyed on {rule_name, scope}, so coverage and findings must
  speak the same key). Declared explicitly per rule — no atom is derived from
  strings at runtime.
  """
  @callback rule_name() :: atom()

  @doc "B-3223: the rule's fallback remediation when a scope maps to no owner."
  @callback remediation() :: map()

  @doc "B-3223: per-finding owner resolution (scope → project/host/unknown)."
  @callback remediation_for(struct()) :: map() | nil

  @doc """
  B-3223: resolve a log finding's owner from its scope, so an alert raised
  from a log line is never routed with owner `"none"`.

    * a project scope → the project's agent (coder handoff);
    * a declared host unit → a gap until B-3220's fenced restart exists, with
      the row's recovery note carried in the finding;
    * anything else → a named gap, never silent `"none"`.
  """
  @spec remediation_for(struct()) :: map()
  def remediation_for(finding) do
    scope = Map.get(finding, :scope_key) || "unknown"

    cond do
      project_ref(scope) ->
        %{
          owner: :agent,
          action: :coder_handoff,
          note: "Log finding attributed to project #{project_ref(scope)}: hand off to its coder."
        }

      unit = host_unit(scope) ->
        %{
          owner: :gap,
          action: nil,
          note:
            "Declared host unit #{unit.name}: #{unit.recovery}. " <>
              "No fenced restart primitive for a running-but-wedged unit yet (B-3220)."
        }

      true ->
        %{
          owner: :gap,
          action: nil,
          note: "Unattributed log scope #{scope}: map it to a project or a declared host unit."
        }
    end
  rescue
    _ ->
      %{owner: :gap, action: nil, note: "Log finding scope could not be resolved."}
  end

  defp project_ref(scope) do
    Attribution.project_id_for_name(scope) ||
      scope
      |> String.split("/", parts: 2)
      |> List.first()
      |> then(&Attribution.project_id_for_name/1)
  end

  defp host_unit(scope) do
    case OpsCenter.Domain.ManagedService.list(authorize?: false) do
      {:ok, services} ->
        Enum.find(services, &(&1.name == scope or &1.name == Path.basename(scope)))

      _ ->
        nil
    end
  end

  defmacro __using__(_opts) do
    quote do
      @behaviour OpsCenter.LogAnalysis.Rule

      @impl true
      def time_range, do: "5m"

      @impl true
      def limit, do: 200

      @impl true
      def scopes(entries) do
        entries
        |> Enum.map(&(&1["service"] || &1["app_name"] || "unknown"))
        |> Enum.uniq()
      end

      # B-1967: `Scanner.submit_alert/2` escalates through `Monitoring`'s
      # dispatch, which reads these from the rule module like a monitoring
      # rule. Without them every escalation logged a `safe_defer_when` warning
      # and fell back to the rescue path for the rest. `:dashboard` = the board,
      # no Discord: a log rule fires often and is a hint, not a page. A rule
      # that should notify overrides `route/0`.
      def route, do: :dashboard
      def slo_id, do: nil
      def remediation_hint, do: nil
      def defer_when, do: []

      # B-3223: Monitoring.Rule.remediation_metadata_for/2 calls these on the
      # log rule just as it does on a monitoring rule.
      @impl true
      def remediation, do: %{owner: :gap, action: nil, note: "Log finding: owner resolved from its scope"}

      @impl true
      def remediation_for(finding), do: OpsCenter.LogAnalysis.Rule.remediation_for(finding)

      defoverridable time_range: 0,
                     limit: 0,
                     scopes: 1,
                     route: 0,
                     slo_id: 0,
                     remediation_hint: 0,
                     defer_when: 0,
                     remediation: 0,
                     remediation_for: 1
    end
  end
end
