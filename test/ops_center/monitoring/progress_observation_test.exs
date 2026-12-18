defmodule OpsCenter.Monitoring.ProgressObservationTest do
  @moduledoc """
  B-3418: the cross-tick memory that makes a progress stall observable. The
  stored observation must be the START of a freeze, not the latest tick —
  otherwise the frozen duration never grows and the rule never fires.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Monitoring.ProgressObservation

  defp obs(finished, at, uid \\ 700_233) do
    %{
      server: "server7",
      batch_uid: uid,
      fingerprint: {:steps, finished},
      finished: finished,
      total: 60_451_021,
      observed_at: at,
      last_rate: nil
    }
  end

  setup do
    # `mix test` boots the app (and its monitoring supervisor); standalone
    # runs of this file may not. Either way, start exactly one store.
    if is_nil(Process.whereis(ProgressObservation)) do
      start_supervised!(ProgressObservation)
    end

    on_exit(fn ->
      Enum.each(["server4", "server5", "server7"], &ProgressObservation.clear/1)
    end)

    :ok
  end

  test "first tick has no previous observation" do
    assert ProgressObservation.observe("server7", obs(100, 1_000), 1_000) == nil
  end

  test "advancing progress resets the clock and records a rate" do
    ProgressObservation.observe("server7", obs(100, 1_000), 1_000)
    previous = ProgressObservation.observe("server7", obs(200, 1_060), 1_060)

    assert previous.finished == 100
    # The stored observation is the advancing one, with a docs/sec rate.
    stored = ProgressObservation.observe("server7", obs(400, 1_160), 1_160)
    assert stored.observed_at == 1_060
    assert stored.last_rate == 10 / 6
  end

  test "frozen progress keeps the ORIGINAL observed_at so the freeze grows" do
    ProgressObservation.observe("server7", obs(100, 1_000), 1_000)
    ProgressObservation.observe("server7", obs(200, 1_060), 1_060)

    for at <- [1_120, 1_180, 1_240] do
      previous = ProgressObservation.observe("server7", obs(200, at), at)
      assert previous.observed_at == 1_060
    end
  end

  test "a uid change resets the streak (different batch, same counters)" do
    ProgressObservation.observe("server7", obs(100, 1_000), 1_000)
    previous = ProgressObservation.observe("server7", obs(100, 1_900, 700_999), 1_900)

    assert previous.batch_uid == 700_233
    # Next tick at the new uid is a fresh observation, not a continuation.
    next = ProgressObservation.observe("server7", obs(100, 2_000, 700_999), 2_000)
    assert next.batch_uid == 700_999
    assert next.observed_at == 1_900
  end

  test "clear/1 forgets the server" do
    ProgressObservation.observe("server4", obs(100, 1_000), 1_000)
    assert :ok = ProgressObservation.clear("server4")
    assert ProgressObservation.observe("server4", obs(100, 2_000), 2_000) == nil
  end

  test "servers are independent" do
    ProgressObservation.observe("server4", obs(100, 1_000), 1_000)
    ProgressObservation.observe("server5", obs(900, 1_000), 1_000)

    assert ProgressObservation.observe("server4", obs(100, 2_000), 2_000).finished == 100
    assert ProgressObservation.observe("server5", obs(900, 2_000), 2_000).finished == 900
  end
end
