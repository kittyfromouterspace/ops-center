defmodule OpsCenter.LogAnalysis.Finding do
  @moduledoc """
  Structured finding produced by a `LogAnalysis.Rule`.

  Findings are intermediate values — the Scanner persists them as
  `Domain.LogFinding` rows. Each finding carries the raw evidence
  (log entries) and a scope (project slug, host, or service name).

  ## Fields

    * `:rule_name` — atom identifying the rule module's short name
    * `:scope_key` — what this finding is about (project slug, host, service)
    * `:severity` — `:critical | :warning | :info`
    * `:message` — short human-readable description
    * `:evidence` — list of raw log entry maps from VictoriaLogs
    * `:metadata` — free-form map for rule-specific data
  """

  @enforce_keys [:rule_name, :severity, :message, :evidence]
  defstruct [
    :rule_name,
    :scope_key,
    :severity,
    :message,
    :evidence,
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          rule_name: atom(),
          scope_key: String.t() | nil,
          severity: :critical | :warning | :info,
          message: String.t(),
          evidence: [map()],
          metadata: map()
        }
end
