defmodule OpsCenter.ControlPlane.Converger.DivergenceRecorderTest do
  @moduledoc """
  B-1011: the Runner emitted `[:ops_center, :converger, :divergence]` telemetry
  that NOTHING consumed — eight convergers, five of them in `:shadow`, all
  surfacing into the void. §1.6 requires the signal be visible before anything
  acts on it, and a shadow soak you cannot read is indistinguishable from a
  converger that is silently inert (the B-768 shape).
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.Converger.DivergenceRecorder, as: Recorder
  alias OpsCenter.Domain.ConvergerDivergence

  @admin %{platform_role: :admin, id: "11111111-1111-1111-1111-111111111111"}

  setup do
    # The recorder writes only on the leader; in test there is no Oban peer, so
    # drive the same code path by asserting on what it writes when it is leader.
    # `LeaderElection.leader?/0` returns true for a single-node test cluster.
    :ok
  end

  defp rows, do: Ash.read!(ConvergerDivergence, actor: @admin)

  defp row_for(key) do
    Enum.find(rows(), &(&1.divergence_key == inspect(key)))
  end

  describe "observed/4" do
    test "records a divergence with the mode it was seen under" do
      Recorder.observed(:fake, {:thing, 1}, %{server: "server4", reason: :missing}, :shadow)

      assert row = row_for({:thing, 1})
      assert row.converger == "fake"
      assert row.mode == :shadow
      assert row.summary =~ "server4"
      assert row.payload["server"] == "server4"
      assert row.first_seen_at
      assert row.last_seen_at
    end

    test "re-observing preserves first_seen_at — the soak needs 'how long'" do
      Recorder.observed(:fake, {:thing, 2}, %{a: 1}, :shadow)
      first = row_for({:thing, 2}).first_seen_at

      Process.sleep(10)
      Recorder.observed(:fake, {:thing, 2}, %{a: 2}, :shadow)

      row = row_for({:thing, 2})
      assert row.first_seen_at == first, "first_seen_at must survive the upsert"
      assert DateTime.after?(row.last_seen_at, first)
      assert row.payload["a"] == 2, "the payload should still refresh"
    end

    test "an observation tick does NOT wipe the last converge outcome" do
      # The trap: if converge_* were in upsert_fields, every tick would blank
      # them and a converger that HAD acted would look like it never had.
      Recorder.observed(:fake, {:thing, 3}, %{a: 1}, :authoritative)
      Recorder.converged(:fake, {:thing, 3}, :verify_failed, :did_not_take)

      Recorder.observed(:fake, {:thing, 3}, %{a: 1}, :authoritative)

      row = row_for({:thing, 3})
      assert row.converge_outcome == :verify_failed
      assert row.converge_error =~ "did_not_take"
      assert row.converge_attempted_at
    end
  end

  describe "converged/4" do
    test "records success against the open divergence" do
      Recorder.observed(:fake, {:thing, 4}, %{a: 1}, :authoritative)
      Recorder.converged(:fake, {:thing, 4}, :ok)

      assert row_for({:thing, 4}).converge_outcome == :ok
    end

    test "is a no-op when the divergence was never observed" do
      assert :ok = Recorder.converged(:fake, {:never, :seen}, :ok)
      assert row_for({:never, :seen}) == nil
    end
  end

  describe "sweep/2 — this is what makes it CURRENT state, not a log" do
    test "clears divergences that have resolved and keeps the live ones" do
      Recorder.observed(:fake, {:gone, 1}, %{a: 1}, :shadow)
      Recorder.observed(:fake, {:still, 2}, %{a: 2}, :shadow)

      Recorder.sweep(:fake, [{:still, 2}])

      assert row_for({:gone, 1}) == nil
      assert row_for({:still, 2})
    end

    test "never touches another converger's rows" do
      Recorder.observed(:fake, {:mine, 1}, %{a: 1}, :shadow)
      Recorder.observed(:other, {:theirs, 1}, %{a: 1}, :shadow)

      Recorder.sweep(:fake, [])

      assert row_for({:mine, 1}) == nil
      assert row_for({:theirs, 1}), "sweeping one converger must not clear another's"
    end

    test "sweeping an empty live set clears that converger entirely" do
      Recorder.observed(:fake, {:a, 1}, %{}, :shadow)
      Recorder.observed(:fake, {:b, 2}, %{}, :shadow)

      Recorder.sweep(:fake, [])

      assert Enum.filter(rows(), &(&1.converger == "fake")) == []
    end
  end

  describe "fail-soft" do
    test "recording never raises into the caller" do
      # Recording is observation, not control: a storage fault must never fail a
      # converger tick, and must certainly never stop a converge mid-flight.
      assert :ok = Recorder.observed(:fake, {:x, 1}, self(), :shadow)
      assert :ok = Recorder.converged(:fake, {:x, 1}, :ok)
      assert :ok = Recorder.sweep(:fake, [{:x, 1}])
    end
  end
end
