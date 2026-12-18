defmodule OpsCenter.Monitoring.Rules.MeiliTransportFailingTest do
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.MeiliReplication
  alias OpsCenter.Monitoring.Rules.MeiliTransportFailing, as: Rule

  @now ~U[2026-12-08 10:54:02Z]

  # The exact reply shape fusebox's `meili_transport_status` gave during the
  # 2026-12-06..08 outage (reason abbreviated).
  @quiesce_undefined {:quiesce_failed,
                      {:quiesce_failed,
                       "exit=1 stderr=** (UndefinedFunctionError) function " <>
                         "ExampleApp.Search.MeiliQuiesce.quiesce/0 is undefined"}}

  describe "MeiliReplication.classify_cycle_status/1" do
    test "a whole-cycle error is a failure, with its start time" do
      started = DateTime.to_unix(@now) - 120

      assert {:failed, @quiesce_undefined, ^started} =
               MeiliReplication.classify_cycle_status(%{
                 phase: :idle,
                 result: {:error, @quiesce_undefined},
                 started_at: started
               })
    end

    test "a cycle that shipped is ok, even with a per-host send error (that is MeiliShipFailing's)" do
      assert :ok =
               MeiliReplication.classify_cycle_status(%{
                 phase: :idle,
                 result: {:ok, %{targets: [{"server4", {:error, :enospc}}]}}
               })
    end

    test "a running cycle, no cycle yet, or garbage is unknown" do
      assert :unknown =
               MeiliReplication.classify_cycle_status(%{phase: :running, result: {:error, :x}})

      assert :unknown = MeiliReplication.classify_cycle_status(%{phase: :idle, result: nil})
      assert :unknown = MeiliReplication.classify_cycle_status({:badrpc, :nodedown})
    end

    test "a missing started_at is nil, not a crash" do
      assert {:failed, :boom, nil} =
               MeiliReplication.classify_cycle_status(%{phase: :idle, result: {:error, :boom}})
    end
  end

  describe "findings_for/2" do
    test "the December 2026 quiesce outage fires one finding naming the reason" do
      started = DateTime.to_unix(@now) - 120

      assert [%{severity: :warning, scope_key: "build"} = f] =
               Rule.findings_for({:failed, @quiesce_undefined, started}, @now)

      assert f.message =~ "failed before shipping"
      assert f.message =~ "quiesce_failed"
      assert f.message =~ "2 min ago"
      assert f.metadata["cycle_started_at"] == started
    end

    test "quiet when the last cycle succeeded or nothing is known" do
      assert Rule.findings_for(:ok, @now) == []
      assert Rule.findings_for(:unknown, @now) == []
    end

    test "no start time still yields a finding" do
      assert [f] = Rule.findings_for({:failed, :snapshot_failed, nil}, @now)
      refute f.message =~ "min ago"
    end
  end

  test "a single failed quiesce does not notify at once: 30 min grace" do
    assert Rule.notify_grace_seconds() == 30 * 60
  end
end
