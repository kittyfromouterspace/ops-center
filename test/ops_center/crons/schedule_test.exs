defmodule OpsCenter.Crons.ScheduleTest do
  @moduledoc """
  B-21: which slot a cron should act on at a given minute. Pure.

  A slot is acted on once: run on time, run late only when `catch_up: :latest`
  and the slot is inside the window, otherwise recorded as missed. A burst of
  every missed slot never happens; only the newest counts.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Crons.Schedule

  defp cron(attrs) do
    Map.merge(
      %{
        schedule: "*/10 * * * *",
        timezone: "Etc/UTC",
        paused: false,
        catch_up: :none,
        catch_up_window_s: 3600,
        last_slot_at: nil,
        inserted_at: ~U[2026-12-23 09:00:00Z]
      },
      Map.new(attrs)
    )
  end

  test "a slot that just passed runs on schedule" do
    assert Schedule.decide(cron(%{}), ~U[2026-12-23 10:20:01Z]) ==
             {:run, ~U[2026-12-23 10:20:00Z], :schedule}
  end

  test "a slot exactly at now counts" do
    assert {:run, ~U[2026-12-23 10:20:00Z], :schedule} =
             Schedule.decide(cron(%{}), ~U[2026-12-23 10:20:00Z])
  end

  test "a slot already acted on is idle" do
    assert Schedule.decide(
             cron(%{last_slot_at: ~U[2026-12-23 10:20:00Z]}),
             ~U[2026-12-23 10:24:00Z]
           ) == :idle
  end

  test "a cron created after the latest slot waits for the next one" do
    assert Schedule.decide(
             cron(%{inserted_at: ~U[2026-12-23 10:21:00Z]}),
             ~U[2026-12-23 10:24:00Z]
           ) == :idle
  end

  test "a late tick inside the on-time grace still runs on schedule" do
    assert {:run, ~U[2026-12-23 10:20:00Z], :schedule} =
             Schedule.decide(
               cron(%{last_slot_at: ~U[2026-12-23 10:10:00Z]}),
               ~U[2026-12-23 10:21:20Z]
             )
  end

  test "a slot missed by an outage is recorded as missed by default" do
    c = cron(%{last_slot_at: ~U[2026-12-23 09:00:00Z]})
    assert Schedule.decide(c, ~U[2026-12-23 10:25:00Z]) == {:missed, ~U[2026-12-23 10:20:00Z]}
  end

  test "catch_up :latest runs only the newest missed slot, inside the window" do
    c = cron(%{last_slot_at: ~U[2026-12-23 09:00:00Z], catch_up: :latest, catch_up_window_s: 600})

    assert Schedule.decide(c, ~U[2026-12-23 10:25:00Z]) ==
             {:run, ~U[2026-12-23 10:20:00Z], :catch_up}
  end

  test "catch_up :latest outside the window is missed" do
    c =
      cron(%{
        schedule: "0 3 * * *",
        last_slot_at: ~U[2026-12-22 03:00:00Z],
        catch_up: :latest,
        catch_up_window_s: 600
      })

    assert Schedule.decide(c, ~U[2026-12-23 05:00:00Z]) == {:missed, ~U[2026-12-23 03:00:00Z]}
  end

  test "a paused cron advances silently, so resuming does not replay the pause" do
    assert Schedule.decide(cron(%{paused: true}), ~U[2026-12-23 10:20:01Z]) ==
             {:paused, ~U[2026-12-23 10:20:00Z]}
  end

  test "slots follow the cron's time zone" do
    c =
      cron(%{
        schedule: "0 9 * * *",
        timezone: "Europe/Rome",
        inserted_at: ~U[2026-12-22 00:00:00Z]
      })

    # 09:00 in Rome in winter is 08:00 UTC.
    assert Schedule.decide(c, ~U[2026-12-23 08:00:30Z]) ==
             {:run, ~U[2026-12-23 08:00:00Z], :schedule}

    # 09:00 UTC is 10:00 in Rome: no new slot once 08:00 UTC was acted on.
    assert Schedule.decide(
             %{c | last_slot_at: ~U[2026-12-23 08:00:00Z]},
             ~U[2026-12-23 09:00:30Z]
           ) == :idle
  end

  test "a job in the DST spring-forward gap runs once, at the first valid minute" do
    c =
      cron(%{
        schedule: "30 2 * * *",
        timezone: "Europe/Rome",
        inserted_at: ~U[2027-03-27 00:00:00Z]
      })

    # 2027-03-28 02:30 does not exist in Rome; 03:00 CEST is 01:00 UTC.
    assert Schedule.decide(c, ~U[2027-03-28 01:00:30Z]) ==
             {:run, ~U[2027-03-28 01:00:00Z], :schedule}
  end

  test "next_at gives the next slot in UTC" do
    assert Schedule.next_at(cron(%{}), ~U[2026-12-23 10:25:00Z]) == ~U[2026-12-23 10:30:00Z]

    assert Schedule.next_at(
             cron(%{schedule: "0 9 * * *", timezone: "Europe/Rome"}),
             ~U[2026-12-23 10:00:00Z]
           ) ==
             ~U[2026-12-24 08:00:00Z]
  end

  test "validate/2 accepts a good spec and refuses bad schedules and zones" do
    assert :ok = Schedule.validate("*/5 * * * *", "Europe/Rome")
    assert {:error, _} = Schedule.validate("every minute", "Etc/UTC")
    assert {:error, _} = Schedule.validate("@reboot", "Etc/UTC")
    assert {:error, _} = Schedule.validate("* * * * *", "Mars/Olympus")
  end
end
