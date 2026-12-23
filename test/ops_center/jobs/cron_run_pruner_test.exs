defmodule OpsCenter.Jobs.CronRunPrunerTest do
  @moduledoc "B-21: run rows are kept 30 days (owner decision 2026-12-23)."
  use OpsCenter.DataCase, async: true
  use Oban.Testing, repo: OpsCenter.Repo

  import OpsCenter.CronFixtures

  alias OpsCenter.Domain.CronRun
  alias OpsCenter.Jobs.CronRunPruner

  test "deletes runs older than 30 days, keeps newer ones" do
    project = project!()
    cron = cron!(project)
    now = DateTime.utc_now()

    for {age_days, slot} <- [{31, ~U[2026-01-01 00:00:00Z]}, {29, ~U[2026-01-02 00:00:00Z]}] do
      CronRun.start!(
        %{
          cron_id: cron.id,
          project_id: project.id,
          slot_at: slot,
          status: :succeeded,
          started_at: DateTime.shift(now, day: -age_days)
        },
        authorize?: false
      )
    end

    assert :ok = perform_job(CronRunPruner, %{})

    assert [%{slot_at: ~U[2026-01-02 00:00:00.000000Z]}] =
             CronRun.for_cron!(cron.id, authorize?: false)
  end
end
