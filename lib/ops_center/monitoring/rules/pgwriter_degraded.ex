defmodule OpsCenter.Monitoring.Rules.PgWriterDegraded do
  @moduledoc """
  B-051: **PgWriter direct Postgres path is degraded — falling back to HTTP.**

  The build agent's `PgWriter` is supposed to be the primary write path
  for artifact registration and queue completion (B-022). When it
  consistently falls back to HTTP, the build pipeline is once again
  dependent on OpsCenter being reachable — undoing the resilience B-022
  introduced.

  ## Detection

  Checks the `:pg_writer_fallback` SLI window for non-zero fallback
  counts in the last 5 minutes. If any fallback events were recorded,
  the direct-write path is degraded.

  ## Scope

  Platform-level (`:build_agent`). There is only one build agent.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Monitoring.BurnRate
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Write-path routing to the primary; Patroni-adjacent."}

  @impl true
  def runbook_path, do: "pgwriter-degraded.md"

  @impl true
  def route, do: :notify

  @impl true
  def evaluate do
    case BurnRate.evaluate(:pg_writer_fallback, :build_agent, :notify) do
      {:burning, rate, ctx} ->
        total_fallbacks =
          ctx.short_failures + ctx.long_failures

        [
          %Finding{
            rule_module: __MODULE__,
            scope_key: "build_agent",
            severity: :warning,
            message:
              "PgWriter direct Postgres path degraded: #{total_fallbacks} fallback(s) to HTTP in the last 5 minutes. " <>
                "Build artifact registration may fail if OpsCenter is unreachable.",
            metadata: %{
              "total_fallbacks" => total_fallbacks,
              "burn_rate" => rate,
              "short_window_failures" => ctx.short_failures,
              "long_window_failures" => ctx.long_failures
            }
          }
        ]

      :ok ->
        []
    end
  end

  @impl true
  def remediation_hint do
    "Check Patroni primary with `patronictl list`. PgWriter may be connecting to a standby. " <>
      "Verify DATABASE_URL in build agent points to the primary (direct WG or PgBouncer on primary host). " <>
      "Run `/usr/local/bin/pgbouncer-leader-update` on the affected server."
  end
end
