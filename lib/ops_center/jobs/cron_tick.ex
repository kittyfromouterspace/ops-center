defmodule OpsCenter.Jobs.CronTick do
  @moduledoc """
  B-21: once a minute, turn each project cron's due slot into one
  `OpsCenter.Jobs.CronRunner` job.

  Inserted by Oban Cron on the peer leader, so it moves with leadership and
  survives the loss of a control-plane host. Exactly-once per slot does not
  rest on this tick: the runner job is unique on (cron, slot, trigger) and the
  runner's first act is inserting a `CronRun` with that identity.

  What happens to a slot is `OpsCenter.Crons.Schedule.decide/2`: run on time,
  run late (`catch_up: :latest`), record as missed, or advance silently while
  paused. The cursor (`Cron.last_slot_at`) moves after the action, so a crash
  between the two re-decides the same slot and the uniqueness absorbs it.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Crons.Schedule
  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.CronRun
  alias OpsCenter.Jobs.CronRunner

  require Logger

  @impl Oban.Worker
  def timeout(_job), do: 45_000

  @impl Oban.Worker
  def perform(_job) do
    tick(DateTime.utc_now())
    :ok
  end

  @doc "One pass over every cron at `now`. Public for tests."
  @spec tick(DateTime.t()) :: :ok
  def tick(now) do
    Cron
    |> Ash.read!(authorize?: false)
    |> Enum.each(fn cron ->
      try do
        act(cron, Schedule.decide(cron, now), now)
      rescue
        e ->
          Logger.warning("CronTick: #{cron.id} (#{cron.name}) skipped: #{Exception.message(e)}",
            component: "cron"
          )
      end
    end)
  end

  # B-42: the app runs a check-in cron itself. Never enqueue or record it;
  # keep the cursor current so the scheduler never looks behind for it.
  defp act(%{kind: :checkin} = cron, decision, _now) when is_tuple(decision), do: advance(cron, elem(decision, 1))

  defp act(cron, :idle, _now) do
    case Schedule.validate(cron.schedule, cron.timezone) do
      :ok ->
        :ok

      {:error, msg} ->
        Logger.warning("CronTick: #{cron.name} cannot be scheduled: #{msg}", component: "cron")
    end
  end

  defp act(cron, {:paused, slot}, _now), do: advance(cron, slot)

  defp act(cron, {:run, slot, trigger}, _now) do
    {:ok, _} = Oban.insert(CronRunner.job(cron.id, slot, trigger))
    advance(cron, slot)
  end

  defp act(cron, {:missed, slot}, now) do
    _ =
      CronRun.start(
        %{
          cron_id: cron.id,
          project_id: cron.project_id,
          slot_at: slot,
          trigger: :schedule,
          status: :skipped_missed,
          started_at: now,
          finished_at: now,
          error: "missed: the scheduler did not run at the slot (catch_up: #{cron.catch_up})"
        },
        authorize?: false
      )

    Logger.warning("cron #{cron.name} skipped_missed slot=#{DateTime.to_iso8601(slot)}",
      component: "cron",
      cron: cron.name,
      cron_status: :skipped_missed
    )

    advance(cron, slot)
  end

  defp advance(cron, slot), do: Cron.advance!(cron, slot, authorize?: false)
end
