defmodule OpsCenter.Monitoring.Finding do
  @moduledoc """
  One symptom-shaped observation that a `Monitoring.Rule` produced.

  Findings are NOT alerts. `Monitoring.dispatch/1` reconciles findings
  against the active `Alert` rows and decides whether to create, update,
  or resolve. A rule that produces zero findings on this tick is asking
  any matching active alerts to resolve.

  ## Fields

    * `:rule_module` — the module that produced this finding. Used for
      runbook lookup and stable dedupe by code path (not by message
      string).
    * `:scope_key` — what this finding is *about*. A project slug for
      per-project rules, `nil` for platform-wide. Combined with the
      rule module to form the dedupe key.
    * `:severity` — `:critical | :warning | :info`. Maps to Discord
      routing tier (`:critical` → page, others → notify or dashboard).
    * `:message` — short human-readable description rendered in Discord
      and on the dashboard. Should be self-contained (don't say "see
      docs").
    * `:metadata` — free-form map. Conventional keys: `recent_decisions`,
      `burn_rate`, `budget_remaining_minutes`, `remediation_hint`.
    * `:project` — slug of the project this finding is ABOUT (the owner).
      Set it whenever the finding names one project; `nil` for a host or
      platform finding. Older rules carry it as `metadata["project_slug"]`
      (or `"project"`/`"slug"`), which `Monitoring.Attribution` still reads.
    * `:affected_projects` — slugs of other projects that feel this finding
      but do not own it (a shared database, a host many projects run on).
      Optional: a host finding gets the host's projects automatically.
    * `:server` — the server this finding is about, if any. Falls back to
      `metadata["server"]` / `"server_name"`.
  """

  @enforce_keys [:rule_module, :severity, :message]
  defstruct [
    :rule_module,
    :scope_key,
    :severity,
    :message,
    :project,
    :server,
    affected_projects: [],
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          rule_module: module(),
          scope_key: String.t() | nil,
          severity: :critical | :warning | :info,
          message: String.t(),
          project: String.t() | nil,
          server: String.t() | nil,
          affected_projects: [String.t()],
          metadata: map()
        }
end
