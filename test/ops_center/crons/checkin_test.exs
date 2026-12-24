defmodule OpsCenter.Crons.CheckinTest do
  @moduledoc "B-42: which slot a check-in belongs to, and how pings become CronRun rows."
  use OpsCenter.DataCase, async: false

  import OpsCenter.CronFixtures

  alias OpsCenter.Crons.Checkin
  alias OpsCenter.Domain.CronRun

  require Ash.Query

  defp checkin_cron!(attrs \\ %{}) do
    cron!(
      project!(),
      Map.merge(%{kind: :checkin, path: nil, schedule: "0 3 * * *", grace_s: 900}, attrs)
    )
  end

  defp runs(cron),
    do: CronRun |> Ash.Query.filter(cron_id == ^cron.id) |> Ash.Query.sort(slot_at: :asc) |> Ash.read!(authorize?: false)

  describe "slot_for/2" do
    test "a ping after the slot belongs to it" do
      c = checkin_cron!()
      assert Checkin.slot_for(c, ~U[2026-12-24 03:07:00Z]) == ~U[2026-12-24 03:00:00Z]
    end

    test "a ping up to a minute early still belongs to the coming slot" do
      c = checkin_cron!()
      assert Checkin.slot_for(c, ~U[2026-12-24 02:59:20Z]) == ~U[2026-12-24 03:00:00Z]
    end

    test "slots are read in the cron's time zone, across DST" do
      c = checkin_cron!(%{schedule: "0 3 * * *", timezone: "Europe/Rome"})
      # Winter: 03:00 Rome is 02:00 UTC; summer: 01:00 UTC.
      assert Checkin.slot_for(c, ~U[2026-12-24 02:10:00Z]) == ~U[2026-12-24 02:00:00Z]
      assert Checkin.slot_for(c, ~U[2027-07-01 01:10:00Z]) == ~U[2027-07-01 01:00:00Z]
    end
  end

  describe "record/4" do
    test "start makes a running row on the slot; success closes it" do
      c = checkin_cron!()

      {:ok, r1} = Checkin.record(c, :start, %{}, ~U[2026-12-24 03:00:05Z])
      assert %{status: :running, trigger: :checkin, slot_at: ~U[2026-12-24 03:00:00.000000Z]} = r1

      {:ok, r2} = Checkin.record(c, :success, %{duration_ms: 42}, ~U[2026-12-24 03:00:50Z])
      assert r2.id == r1.id
      assert %{status: :succeeded, duration_ms: 42, finished_at: %DateTime{}} = r2
      assert length(runs(c)) == 1
    end

    test "a long job's result lands on the slot it started on" do
      c = checkin_cron!(%{schedule: "0 * * * *"})
      {:ok, started} = Checkin.record(c, :start, %{}, ~U[2026-12-24 03:00:10Z])
      {:ok, done} = Checkin.record(c, :success, %{}, ~U[2026-12-24 05:20:00Z])

      assert done.id == started.id
      assert done.slot_at == ~U[2026-12-24 03:00:00.000000Z]
      assert done.duration_ms == 2 * 3600 * 1000 + 19 * 60 * 1000 + 50 * 1000
    end

    test "a success without a start is recorded finished on its slot" do
      c = checkin_cron!()
      {:ok, r} = Checkin.record(c, :success, %{}, ~U[2026-12-24 03:04:00Z])
      assert %{status: :succeeded, slot_at: ~U[2026-12-24 03:00:00.000000Z]} = r
    end

    test "repeated pings for one slot are idempotent" do
      c = checkin_cron!()
      for _ <- 1..3, do: {:ok, _} = Checkin.record(c, :start, %{}, ~U[2026-12-24 03:00:05Z])
      for _ <- 1..2, do: {:ok, _} = Checkin.record(c, :success, %{}, ~U[2026-12-24 03:01:00Z])
      assert [%{status: :succeeded}] = runs(c)
    end

    test "a running row older than a day is not closed by a new result" do
      c = checkin_cron!(%{schedule: "0 3 * * *"})
      {:ok, old} = Checkin.record(c, :start, %{}, ~U[2026-12-22 03:00:05Z])
      {:ok, new} = Checkin.record(c, :success, %{}, ~U[2026-12-24 03:01:00Z])

      refute new.id == old.id
      assert [%{status: :running}, %{status: :succeeded}] = runs(c)
    end

    test "only a short error class is kept" do
      c = checkin_cron!()
      {:ok, r} = Checkin.record(c, :fail, %{error: "TimeoutError"}, ~U[2026-12-24 03:01:00Z])
      assert r.error == "TimeoutError"

      {:ok, r} =
        Checkin.record(
          c,
          :fail,
          %{error: "user jane@example.org failed"},
          ~U[2026-12-25 03:01:00Z]
        )

      assert r.error == nil
    end

    test "only check-in crons take check-ins" do
      http = cron!(project!())

      assert {:error, :not_a_checkin_cron} =
               Checkin.record(http, :success, %{}, DateTime.utc_now())
    end
  end
end
