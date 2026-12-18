defmodule OpsCenter.Monitoring.Rules.RebootWaveAbortedTest do
  @moduledoc "B-3046: the latest real reboot wave aborting is an alert, cleared by a newer wave."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.RebootWave
  alias OpsCenter.Monitoring.Rules.RebootWaveAborted

  defp wave!(attrs) do
    {:ok, w} =
      RebootWave.create_wave(
        Map.merge(
          %{
            target_key: "server4@7.0.0-44-generic",
            dry_run: false,
            status: :completed,
            hosts: []
          },
          attrs
        ),
        authorize?: false
      )

    w
  end

  test "nothing when no real wave has run" do
    wave!(%{dry_run: true, status: :completed})
    assert RebootWaveAborted.evaluate() == []
  end

  test "the latest real wave aborted: one finding naming the host and the reason" do
    wave!(%{
      status: :aborted,
      completed_at: DateTime.utc_now(),
      abort_reason: "server4: no_switchover_candidate: server5 lag 4096",
      hosts: [
        %{"server" => "server6", "state" => "done"},
        %{"server" => "server4", "state" => "aborted"}
      ]
    })

    assert [f] = RebootWaveAborted.evaluate()
    assert f.scope_key == "reboot_wave"
    assert f.severity == :warning
    assert f.message =~ "ABORTED on server4"
    assert f.message =~ "no_switchover_candidate"
    assert f.metadata["server"] == "server4"
  end

  test "a newer real wave clears it (the resume is the remediation)" do
    wave!(%{status: :aborted, completed_at: DateTime.utc_now(), abort_reason: "x"})
    Process.sleep(5)
    wave!(%{status: :active, active_slot: true})
    assert RebootWaveAborted.evaluate() == []
  end

  test "an abort older than a week is history, not an alert" do
    wave!(%{
      status: :aborted,
      completed_at: DateTime.shift(DateTime.utc_now(), day: -9),
      abort_reason: "x"
    })

    assert RebootWaveAborted.evaluate() == []
  end
end
