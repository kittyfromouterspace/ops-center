defmodule OpsCenter.Monitoring.Rules.BuildStepFailures do
  @moduledoc """
  Cross-repo alert: Build compile step failure rate > 10%.

  Fires when the `:build_step` SLI window for a project shows a
  30-minute burn rate > 6× (i.e. significantly more build failures
  than expected). This means the build_agent is experiencing
  persistent compile or test failures.

  ## Scope

  Per project slug. Only projects with enough data (> 10 total events)
  are evaluated.

  ## Runbook

  `infrastructure/runbooks/build-step-failures.md`
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.SliWindow

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "A build failing is a code problem for the project owner."}

  @impl true
  def runbook_path, do: "build-step-failures.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "C"

  @impl true
  def remediation_hint do
    "Inspect the build_agent logs on whichever build host currently runs it " <>
      "(`fusebox-ctl list` on the `build_hosts` group — server1 was decommissioned 2026-06-17). " <>
      "Check for compile errors, test failures, or missing dependencies. " <>
      "Verify ops_center_runtime dep has not broken the build contract."
  end

  # B-1063: this was `DateTime.add(DateTime.utc_now(), 30, :day)` — computed at
  # CALL time, so the shadow window receded 30 days on every evaluation and the
  # rule could never graduate. `shadow_until` must be a fixed instant, or it is
  # not a window at all. Pinned to a real one-week observed soak from the fix.
  @impl true
  def shadow_until, do: ~U[2026-09-10 00:00:00Z]

  @impl true
  def evaluate do
    scopes = SliWindow.all_scopes(:build_step)

    scopes
    |> Enum.filter(fn {_scope, _good, total} -> total > 10 end)
    |> Enum.flat_map(fn {scope, _good, _total} ->
      case SliWindow.burn_rate(:build_step, scope, 30) do
        {:ok, rate} when rate > 6.0 ->
          [
            %Finding{
              rule_module: __MODULE__,
              scope_key: to_string(scope),
              severity: :warning,
              message: "Build step burn rate #{Float.round(rate, 1)}× for #{scope} (threshold: 6×)",
              metadata: %{
                "project_slug" => to_string(scope),
                "burn_rate" => rate
              }
            }
          ]

        _ ->
          []
      end
    end)
  end
end
