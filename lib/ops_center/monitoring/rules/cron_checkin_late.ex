defmodule OpsCenter.Monitoring.Rules.CronCheckinLate do
  @moduledoc """
  B-42: a check-in cron (kind `:checkin`, run by the app itself) did not
  report a successful run in time, or reported a failure. Two shapes:

    * the newest slot older than the cron's `grace_s` has no `succeeded`
      check-in (no ping at all, or a `start` with no result);
    * the newest check-in reported `fail`.

  Slots before the cron was declared never count. Paused crons never alert.
  Resolves with the next successful check-in.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Crons.Health
  alias OpsCenter.Crons.Schedule
  alias OpsCenter.Monitoring.Finding

  @impl true
  def runbook_path, do: "cron-checkin-late.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2027-01-07 00:00:00Z]

  @impl true
  def remediation,
    do: %{owner: :human, action: nil, note: "The job runs inside the app; its owner fixes the job or its scheduler."}

  @impl true
  def remediation_hint do
    "A job the app schedules itself did not report success in time. Read cron_runs for the cron: " <>
      "no row means the app's scheduler did not run it (or could not reach OpsCenter); a start " <>
      "without a result means it hung or crashed; fail carries the error class. Check the app's own logs."
  end

  @impl true
  def evaluate do
    now = DateTime.utc_now()
    findings(Health.snapshot(now), now)
  end

  def findings(entries, now) do
    for %{cron: %{paused: false, kind: :checkin} = c} = e <- entries,
        reason = reason(e, now),
        reason != nil do
      %Finding{
        rule_module: __MODULE__,
        scope_key: Health.scope(e),
        project: e.project,
        severity: :warning,
        message: "Cron #{c.name} on #{e.project}: #{reason}",
        metadata: %{"project" => e.project, "cron" => c.name, "grace_s" => c.grace_s}
      }
    end
  end

  defp reason(%{cron: c, runs: runs}, now) do
    checkins = Enum.filter(runs, &(&1.trigger == :checkin))
    due = Schedule.slot_at_or_before(c, DateTime.shift(now, second: -c.grace_s))

    case checkins do
      [%{status: :failed} = r | _] ->
        "the check-in for the slot at #{fmt(r.slot_at)} reported fail" <>
          if(r.error, do: " (#{r.error}).", else: ".")

      _ ->
        late(c, checkins, due)
    end
  end

  defp late(_c, _checkins, nil), do: nil

  defp late(c, checkins, due) do
    cond do
      declared_after?(c, due) ->
        nil

      Enum.any?(checkins, &(&1.status == :succeeded and DateTime.compare(&1.slot_at, due) != :lt)) ->
        nil

      Enum.any?(checkins, &(&1.status == :running and DateTime.compare(&1.slot_at, due) == :eq)) ->
        "the run for the slot at #{fmt(due)} started but reported no success within #{c.grace_s}s."

      true ->
        "no success check-in for the slot at #{fmt(due)} within #{c.grace_s}s."
    end
  end

  defp declared_after?(%{inserted_at: %DateTime{} = at}, due), do: DateTime.before?(due, at)

  defp declared_after?(_c, _due), do: false

  defp fmt(at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
