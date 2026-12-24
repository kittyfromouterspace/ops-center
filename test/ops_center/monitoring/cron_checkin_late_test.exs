defmodule OpsCenter.Monitoring.CronCheckinLateTest do
  @moduledoc """
  B-42: CronCheckinLate fires when a check-in cron's newest slot past its
  grace has no success, or when the newest check-in reported a failure. The
  phase 1 rules leave check-in crons alone, so one problem raises one alert.
  """
  use OpsCenter.DataCase, async: false

  import OpsCenter.CronFixtures

  alias OpsCenter.Crons.Checkin
  alias OpsCenter.Crons.Health
  alias OpsCenter.Domain.Cron
  alias OpsCenter.Monitoring.Rules.CronCheckinLate
  alias OpsCenter.Monitoring.Rules.CronFailed
  alias OpsCenter.Monitoring.Rules.CronMissed
  alias OpsCenter.Monitoring.Rules.CronNoReplica
  alias OpsCenter.Monitoring.Rules.CronOverrun

  defp backdate!(cron, at) do
    OpsCenter.Repo.query!("UPDATE crons SET inserted_at = $1 WHERE id = $2", [
      at,
      Ecto.UUID.dump!(cron.id)
    ])

    Ash.get!(Cron, cron.id, authorize?: false)
  end

  # Hourly check-in cron, 15 min grace, declared long ago.
  defp hourly!(attrs \\ %{}) do
    project!()
    |> cron!(
      Map.merge(
        %{name: "export", kind: :checkin, path: nil, schedule: "0 * * * *", grace_s: 900},
        attrs
      )
    )
    |> backdate!(~U[2026-12-01 00:00:00Z])
  end

  defp findings(now), do: CronCheckinLate.findings(Health.snapshot(now), now)

  test "no success after the slot plus grace fires" do
    c = hourly!()
    assert [f] = findings(~U[2026-12-24 10:16:00Z])
    assert f.message =~ "export"
    assert f.message =~ "10:00"
    assert f.metadata["cron"] == c.name
  end

  test "inside the grace it is quiet (the previous slot succeeded)" do
    c = hourly!()
    {:ok, _} = Checkin.record(c, :success, %{}, ~U[2026-12-24 09:02:00Z])
    assert findings(~U[2026-12-24 10:14:00Z]) == []
  end

  test "a success for the slot keeps it quiet" do
    c = hourly!()
    {:ok, _} = Checkin.record(c, :success, %{}, ~U[2026-12-24 10:03:00Z])
    assert findings(~U[2026-12-24 10:30:00Z]) == []
  end

  test "a success for an older slot does not cover the newest one" do
    c = hourly!()
    {:ok, _} = Checkin.record(c, :success, %{}, ~U[2026-12-24 09:03:00Z])
    assert [_] = findings(~U[2026-12-24 10:30:00Z])
  end

  test "a start without a success past the grace fires" do
    c = hourly!()
    {:ok, _} = Checkin.record(c, :start, %{}, ~U[2026-12-24 10:00:05Z])
    assert [f] = findings(~U[2026-12-24 10:30:00Z])
    assert f.message =~ "no success"
  end

  test "a reported failure fires at once, until the next success" do
    c = hourly!()
    {:ok, _} = Checkin.record(c, :fail, %{error: "PDOException"}, ~U[2026-12-24 10:02:00Z])
    assert [f] = findings(~U[2026-12-24 10:05:00Z])
    assert f.message =~ "fail"
    assert f.message =~ "PDOException"

    {:ok, _} = Checkin.record(c, :success, %{}, ~U[2026-12-24 11:01:00Z])
    assert findings(~U[2026-12-24 11:05:00Z]) == []
  end

  test "a cron declared after the due slot does not fire for it" do
    project!()
    |> cron!(%{name: "fresh", kind: :checkin, path: nil, schedule: "0 * * * *", grace_s: 900})
    |> backdate!(~U[2026-12-24 10:20:00Z])
    |> then(fn _ -> assert findings(~U[2026-12-24 10:30:00Z]) == [] end)
  end

  test "paused crons never fire" do
    hourly!(%{paused: true})
    assert findings(~U[2026-12-24 10:30:00Z]) == []
  end

  test "http crons are not this rule's business" do
    project!() |> cron!(%{name: "web"}) |> backdate!(~U[2026-12-01 00:00:00Z])
    assert findings(~U[2026-12-24 10:30:00Z]) == []
  end

  test "the grace is read in the cron's time zone across DST" do
    # 03:00 Europe/Rome is 01:00 UTC in summer.
    c = hourly!(%{schedule: "0 3 * * *", timezone: "Europe/Rome", grace_s: 1800})
    {:ok, _} = Checkin.record(c, :success, %{}, ~U[2027-06-30 01:05:00Z])
    assert findings(~U[2027-07-01 01:20:00Z]) == []
    assert [_] = findings(~U[2027-07-01 01:31:00Z])
    {:ok, _} = Checkin.record(c, :success, %{}, ~U[2027-07-01 01:10:00Z])
    assert findings(~U[2027-07-01 01:31:00Z]) == []
  end

  describe "phase 1 rules skip check-in crons" do
    test "a failed check-in raises CronCheckinLate only" do
      c = hourly!(%{schedule: "*/5 * * * *"})
      now = DateTime.truncate(DateTime.utc_now(), :second)

      for ago <- [900, 600, 300] do
        {:ok, _} = Checkin.record(c, :fail, %{}, DateTime.shift(now, second: -ago))
      end

      entries = Health.snapshot(now)
      assert CronFailed.findings(entries, now) == []
      assert CronMissed.findings(entries) == []
      assert CronOverrun.findings(entries, now) == []
      assert CronNoReplica.findings(entries) == []
      assert [_] = CronCheckinLate.findings(entries, now)
    end

    test "a long-running check-in is not an overrun, and a behind cursor is not a miss" do
      c = hourly!(%{schedule: "* * * * *"})
      now = DateTime.truncate(DateTime.utc_now(), :second)
      {:ok, _} = Checkin.record(c, :start, %{}, DateTime.shift(now, hour: -2))

      entries = Health.snapshot(now)
      assert CronOverrun.findings(entries, now) == []
      assert CronMissed.findings(entries) == []
    end
  end
end
