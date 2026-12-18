defmodule OpsCenter.Monitoring.Rules.ConvergerActionFailing do
  @moduledoc """
  B-2525: an **authoritative converger that keeps failing to act**.

  A converger's whole promise is "this divergence class heals without a
  human". When its action itself fails, every rule that reports the divergence
  says *what* is wrong, and nothing says *the repair is broken*. The two look
  identical from the outside: a divergence that is open and a converger that is
  enabled.

  `Convergers.PatroniMember` ran authoritative from 2026-07 and failed on every
  attempt with `sudo: a password is required` (fusebox had no grant to restart
  patroni). On 2026-11-07 it found a compute host absent from the Patroni DCS at 05:19,
  failed, and the cluster ran 3 h on two voters until a human restarted it. The
  failure was a single `Logger.error` line.

  ## Detection

  `ConvergerDivergence` is a current-state table: a row exists only while its
  divergence is still being observed, and the Runner sweeps it when it clears.
  So an open row whose **last** converge attempt ended `:error` or
  `:verify_failed` is, by construction, a repair that did not take and a
  problem that is still there. One finding per (converger, divergence).

    * `:warning` as soon as the failed attempt is recorded;
    * `:critical` once the divergence has been open longer than
      #{30} minutes — long past any converger's rate limit, so at least one
      retry has also failed or never happened.

  A row whose `last_seen_at` is stale (> #{10} min) is ignored: that means the
  recorder stopped, which is a different failure with its own alerts, not
  evidence about this divergence.

  Ships in shadow (dashboard) for a week per §5.6 before it pages.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.ConvergerDivergence
  alias OpsCenter.Monitoring.Finding

  @failed_outcomes [:error, :verify_failed]
  @critical_after_seconds 30 * 60
  @stale_after_seconds 10 * 60

  @impl true
  def remediation,
    do: %{
      owner: :human,
      action: nil,
      note: "The repair mechanism itself is broken; the error text says why (permissions, RPC, verify)."
    }

  @impl true
  def category, do: :platform

  @impl true
  def runbook_path, do: "converger-action-failing.md"

  @impl true
  def route, do: :page

  # Shadow for one week (§5.6) before it pages.
  @impl true
  def shadow_until, do: ~U[2026-11-14 00:00:00Z]

  @impl true
  def remediation_hint do
    "A converger in :authoritative mode tried to heal a divergence and failed. Read the finding's " <>
      "converge_error, fix the cause (often a missing sudoers grant or an RPC fault), and fix the " <>
      "underlying divergence by hand in the meantime. See /drift."
  end

  @impl true
  def evaluate do
    case SafeRead.read(ConvergerDivergence, authorize?: false) do
      {:ok, rows} -> findings_for(rows, DateTime.utc_now())
      {:error, _} -> []
    end
  end

  @doc "Pure evaluation over divergence rows at `now`. Public for tests."
  @spec findings_for([map()], DateTime.t()) :: [Finding.t()]
  def findings_for(rows, now) do
    rows
    |> Enum.filter(&failing?(&1, now))
    |> Enum.map(&finding(&1, now))
  end

  defp failing?(row, now) do
    row.mode == :authoritative and row.converge_outcome in @failed_outcomes and fresh?(row, now)
  end

  defp fresh?(%{last_seen_at: %DateTime{} = seen}, now), do: DateTime.diff(now, seen, :second) < @stale_after_seconds

  defp fresh?(_, _), do: false

  defp finding(row, now) do
    open_s = open_seconds(row, now)
    severity = if open_s >= @critical_after_seconds, do: :critical, else: :warning

    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{row.converger}:#{row.divergence_key}",
      severity: severity,
      message:
        "Converger #{row.converger} failed to heal #{row.summary || row.divergence_key} " <>
          "(open #{div(open_s, 60)} min, last outcome #{row.converge_outcome}): " <>
          String.slice(row.converge_error || "no error recorded", 0, 300),
      metadata: %{
        "converger" => row.converger,
        "divergence_key" => row.divergence_key,
        "converge_outcome" => to_string(row.converge_outcome),
        "converge_error" => row.converge_error,
        "first_seen_at" => row.first_seen_at && DateTime.to_iso8601(row.first_seen_at),
        "converge_attempted_at" => row.converge_attempted_at && DateTime.to_iso8601(row.converge_attempted_at)
      }
    }
  end

  defp open_seconds(%{first_seen_at: %DateTime{} = first}, now), do: max(DateTime.diff(now, first, :second), 0)

  defp open_seconds(_, _), do: 0
end
