defmodule OpsCenter.Crons.Health do
  @moduledoc """
  B-21: what the cron alert rules read. One entry per cron: the cron (with
  its project slug), its newest runs, and whether the scheduler has fallen
  behind its cursor. Database only; the rules never call a project.
  """

  alias OpsCenter.Crons.Schedule
  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.CronRun

  @runs 10
  # The tick runs every minute; a slot unacted on after this long means it
  # is not running (or not reaching this cron).
  @behind_s 300

  @type entry :: %{cron: struct(), project: String.t(), runs: [struct()], behind?: boolean()}

  @spec snapshot(DateTime.t()) :: [entry()]
  def snapshot(now \\ DateTime.utc_now()) do
    Cron
    |> Ash.Query.load(:project)
    |> Ash.read!(authorize?: false)
    |> Enum.map(fn c ->
      %{
        cron: c,
        project: c.project && c.project.slug,
        runs: CronRun.for_cron!(c.id, authorize?: false, query: [limit: @runs]),
        behind?: behind?(c, now)
      }
    end)
  rescue
    _ -> []
  end

  @doc "Runs that finished with an answer about the job (not skipped, not in flight)."
  def finished(runs), do: Enum.filter(runs, &(&1.status in [:succeeded, :failed, :timeout, :no_replica, :interrupted]))

  @doc "Seconds between two consecutive slots (approximate for irregular schedules)."
  def interval_s(cron, now) do
    with %DateTime{} = n1 <- Schedule.next_at(cron, now),
         %DateTime{} = n2 <- Schedule.next_at(cron, DateTime.shift(n1, minute: 1)) do
      DateTime.diff(n2, n1)
    else
      _ -> 86_400
    end
  end

  def scope(%{project: p, cron: c}), do: "#{p}/#{c.name}"

  @doc """
  B-42: whether the control plane runs this cron. The runner-based rules
  (failed, missed, overrun, no replica) skip check-in crons; those have their
  own rule (`CronCheckinLate`), so one problem raises one alert.
  """
  def run_by_control_plane?(%{kind: :checkin}), do: false
  def run_by_control_plane?(_cron), do: true

  defp behind?(%{paused: true}, _now), do: false

  # Asked as of five minutes ago: would the scheduler still have had a slot to
  # act on then? If so, nothing has acted on it since.
  defp behind?(cron, now) do
    case Schedule.decide(cron, DateTime.shift(now, second: -@behind_s)) do
      {:run, _, _} -> true
      {:missed, _} -> true
      _ -> false
    end
  end
end
