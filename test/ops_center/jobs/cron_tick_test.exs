defmodule OpsCenter.Jobs.CronTickTest do
  @moduledoc "B-21: the per-minute tick turns due slots into runner jobs, once."
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import OpsCenter.CronFixtures

  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.CronRun
  alias OpsCenter.Jobs.CronRunner
  alias OpsCenter.Jobs.CronTick

  require Ash.Query

  defp backdate!(cron, at) do
    OpsCenter.Repo.query!("UPDATE crons SET inserted_at = $1 WHERE id = $2", [
      at,
      Ecto.UUID.dump!(cron.id)
    ])

    Ash.get!(Cron, cron.id, authorize?: false)
  end

  defp runs(cron), do: CronRun |> Ash.Query.filter(cron_id == ^cron.id) |> Ash.read!(authorize?: false)

  test "enqueues one runner job for a due slot and advances the cursor" do
    project = project!()
    cron = backdate!(cron!(project), ~U[2026-12-23 09:00:00Z])

    CronTick.tick(~U[2026-12-23 10:20:05Z])

    assert_enqueued(
      worker: CronRunner,
      queue: :crons,
      args: %{"cron_id" => cron.id, "slot_at" => "2026-12-23T10:20:00Z", "trigger" => "schedule"}
    )

    assert Ash.get!(Cron, cron.id, authorize?: false).last_slot_at ==
             ~U[2026-12-23 10:20:00.000000Z]
  end

  test "a second tick in the same minute enqueues nothing more" do
    project = project!()
    backdate!(cron!(project), ~U[2026-12-23 09:00:00Z])

    CronTick.tick(~U[2026-12-23 10:20:05Z])
    CronTick.tick(~U[2026-12-23 10:20:40Z])

    assert length(all_enqueued(worker: CronRunner)) == 1
  end

  test "a missed slot is recorded, not run, by default" do
    project = project!()
    cron = cron!(project)
    Cron.advance!(cron, ~U[2026-12-23 08:00:00Z], authorize?: false)

    CronTick.tick(~U[2026-12-23 10:25:00Z])

    refute_enqueued(worker: CronRunner)
    assert [%{status: :skipped_missed, slot_at: ~U[2026-12-23 10:20:00.000000Z]}] = runs(cron)
  end

  test "catch_up :latest enqueues the newest missed slot as a catch-up" do
    project = project!()
    cron = cron!(project, %{catch_up: :latest})
    Cron.advance!(cron, ~U[2026-12-23 08:00:00Z], authorize?: false)

    CronTick.tick(~U[2026-12-23 10:25:00Z])

    assert_enqueued(worker: CronRunner, args: %{"cron_id" => cron.id, "trigger" => "catch_up"})
  end

  test "a paused cron advances without running or recording" do
    project = project!()
    cron = backdate!(cron!(project, %{paused: true}), ~U[2026-12-23 09:00:00Z])

    CronTick.tick(~U[2026-12-23 10:20:05Z])

    refute_enqueued(worker: CronRunner)
    assert runs(cron) == []

    assert Ash.get!(Cron, cron.id, authorize?: false).last_slot_at ==
             ~U[2026-12-23 10:20:00.000000Z]
  end

  test "one broken cron does not stop the others" do
    project = project!()
    good = backdate!(cron!(project), ~U[2026-12-23 09:00:00Z])
    bad = backdate!(cron!(project), ~U[2026-12-23 09:00:00Z])
    # A spec the resource would refuse today, written around it.
    OpsCenter.Repo.query!("UPDATE crons SET timezone = 'Mars/Olympus' WHERE id = $1", [
      Ecto.UUID.dump!(bad.id)
    ])

    CronTick.tick(~U[2026-12-23 10:20:05Z])

    assert_enqueued(worker: CronRunner, args: %{"cron_id" => good.id})
  end

  test "the platform crontab runs the tick every minute and the pruner daily" do
    crontab =
      Enum.find_value(Application.get_env(:ops_center, Oban)[:plugins], fn
        {Oban.Plugins.Cron, opts} -> opts[:crontab]
        _ -> nil
      end)

    assert {"*/1 * * * *", CronTick} in crontab
    assert Enum.any?(crontab, &match?({_, OpsCenter.Jobs.CronRunPruner}, &1))
    assert :crons in Keyword.keys(Application.get_env(:ops_center, Oban)[:queues])
  end

  test "perform/1 is wired to the current time" do
    assert :ok = perform_job(CronTick, %{})
  end
end
