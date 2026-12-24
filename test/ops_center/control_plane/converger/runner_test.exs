defmodule OpsCenter.ControlPlane.Converger.RunnerTest do
  @moduledoc """
  B-628: the generic Converger runner drives a module through the §3.8 loop —
  observe → surface → (authoritative) converge → verify → rate-limit — with the
  right gating. Exercised via `run_tick/2` (no GenServer) against a fake Converger.
  """
  # B-23: DataCase, not ExUnit.Case. run_tick writes (DivergenceRecorder, with
  # the test config's `converger_divergence_writer: :any`), and without its own
  # sandbox owner those writes rode on whatever shared owner an earlier test
  # left behind: "owner exited" when that owner was being torn down.
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.Converger
  alias OpsCenter.ControlPlane.Converger.Runner

  # A fake Converger whose behaviour is scripted through an Agent named after it.
  defmodule FakeConverger do
    @moduledoc false
    @behaviour Converger

    @impl true
    def name, do: :fake

    @impl true
    def interval_ms, do: 1000

    @impl true
    def rate_limit_ms, do: 100_000

    @impl true
    def mode, do: get(:mode)

    @impl true
    def observe, do: get(:observe)

    @impl true
    def diagnose(_observed), do: get(:divergences)

    @impl true
    def converge(d) do
      Agent.update(__MODULE__, fn s -> %{s | converged: s.converged ++ [d]} end)
      get(:converge_result)
    end

    @impl true
    def verify(d) do
      Agent.update(__MODULE__, fn s -> %{s | verified: s.verified ++ [d]} end)
      get(:verify_result)
    end

    defp get(k), do: Agent.get(__MODULE__, &Map.fetch!(&1, k))
  end

  setup do
    # B-1043: converging is leader-gated. There is no Oban peer in the test node,
    # so `LeaderElection.leader?/0` correctly fails closed and every converge
    # would be skipped. Assert leadership by default and flip it explicitly in the
    # test that covers the gate itself.
    Application.put_env(:ops_center, :converger_leader_check, fn -> true end)
    on_exit(fn -> Application.delete_env(:ops_center, :converger_leader_check) end)

    start_supervised!(%{
      id: FakeConverger,
      start:
        {Agent, :start_link,
         [
           fn ->
             %{
               mode: :authoritative,
               observe: {:ok, :truth},
               divergences: [],
               converge_result: :ok,
               verify_result: :ok,
               converged: [],
               verified: []
             }
           end,
           [name: FakeConverger]
         ]}
    })

    :ok
  end

  defp set(kvs), do: Agent.update(FakeConverger, fn s -> Enum.into(kvs, s) end)
  defp converged, do: Agent.get(FakeConverger, & &1.converged)
  defp verified, do: Agent.get(FakeConverger, & &1.verified)
  defp fresh_state, do: %{mod: FakeConverger, last_converge: %{}, first_seen: %{}}

  test ":disabled → never observes or converges" do
    set(mode: :disabled, divergences: [:d1])
    Runner.run_tick(FakeConverger, fresh_state())
    assert converged() == []
  end

  test ":shadow → surfaces + diagnoses but never converges" do
    set(mode: :shadow, divergences: [:d1, :d2])
    Runner.run_tick(FakeConverger, fresh_state())
    assert converged() == []
    assert verified() == []
  end

  test "B-1043: a non-leader surfaces but never converges" do
    # Every ops_center replica runs a Runner for every Converger, and
    # `last_converge` lives in this process's state — so without this gate the
    # rate limit bounds a NODE, not the fleet. Two replicas restarting the
    # serving Meilisearch 46 s apart is what that cost (B-1043).
    Application.put_env(:ops_center, :converger_leader_check, fn -> false end)
    set(mode: :authoritative, divergences: [:d1, :d2])
    Runner.run_tick(FakeConverger, fresh_state())
    assert converged() == []
    assert verified() == []
  end

  test "B-1043: a module that opts out of singleton? converges on every node" do
    defmodule HostLocalConverger do
      @moduledoc false
      @behaviour Converger

      def name, do: :host_local
      def interval_ms, do: 1000
      def mode, do: :authoritative
      def observe, do: {:ok, :truth}
      def diagnose(_), do: [:local]
      def singleton?, do: false

      def converge(d) do
        Agent.update(FakeConverger, fn s -> %{s | converged: s.converged ++ [d]} end)
        :ok
      end
    end

    Application.put_env(:ops_center, :converger_leader_check, fn -> false end)

    Runner.run_tick(HostLocalConverger, %{
      mod: HostLocalConverger,
      last_converge: %{},
      first_seen: %{}
    })

    assert converged() == [:local]
  end

  describe "B-1044: confirmation window — never converge on the tick that discovers it" do
    defmodule ConfirmingConverger do
      @moduledoc false
      @behaviour Converger

      def name, do: :confirming
      def interval_ms, do: 1000
      def confirm_after_ms, do: 60_000
      def mode, do: :authoritative
      def observe, do: {:ok, :truth}
      def diagnose(_), do: Agent.get(FakeConverger, & &1.divergences)

      def converge(d) do
        Agent.update(FakeConverger, fn s -> %{s | converged: s.converged ++ [d]} end)
        :ok
      end
    end

    defp confirming_state, do: %{mod: ConfirmingConverger, last_converge: %{}, first_seen: %{}}

    test "a first sighting is deferred" do
      set(divergences: [:d1])
      Runner.run_tick(ConfirmingConverger, confirming_state())
      assert converged() == []
    end

    test "still deferred on a later tick inside the window" do
      set(divergences: [:d1])
      state = Runner.run_tick(ConfirmingConverger, confirming_state())
      Runner.run_tick(ConfirmingConverger, state)
      assert converged() == []
    end

    test "converges once the divergence has outlived the window" do
      set(divergences: [:d1])
      state = Runner.run_tick(ConfirmingConverger, confirming_state())
      assert converged() == []

      # Backdate the first sighting rather than sleeping a minute.
      aged = %{state | first_seen: %{d1: System.monotonic_time(:millisecond) - 90_000}}
      Runner.run_tick(ConfirmingConverger, aged)
      assert converged() == [:d1]
    end

    test "a divergence that CLEARS forgets its stamp, so a recurrence re-serves the window" do
      # Without this, a divergence seen hours ago and long resolved would be
      # converged instantly the moment it reappeared.
      set(divergences: [:d1])
      state = Runner.run_tick(ConfirmingConverger, confirming_state())
      assert Map.has_key?(state.first_seen, :d1)

      set(divergences: [])
      state = Runner.run_tick(ConfirmingConverger, state)
      refute Map.has_key?(state.first_seen, :d1)

      set(divergences: [:d1])
      state = Runner.run_tick(ConfirmingConverger, state)
      assert converged() == []
      assert Map.has_key?(state.first_seen, :d1)
    end

    test "a converger that does not opt in still converges on first sight" do
      set(mode: :authoritative, divergences: [:d1])
      Runner.run_tick(FakeConverger, fresh_state())
      assert converged() == [:d1]
    end
  end

  test ":authoritative → converges + verifies each divergence" do
    set(mode: :authoritative, divergences: [:d1, :d2])
    Runner.run_tick(FakeConverger, fresh_state())
    assert converged() == [:d1, :d2]
    assert verified() == [:d1, :d2]
  end

  test "no divergences → nothing to converge" do
    set(mode: :authoritative, divergences: [])
    Runner.run_tick(FakeConverger, fresh_state())
    assert converged() == []
  end

  test "observe error skips the tick" do
    set(mode: :authoritative, observe: {:error, :unreachable}, divergences: [:d1])
    Runner.run_tick(FakeConverger, fresh_state())
    assert converged() == []
  end

  test "rate-limit: the same divergence is not re-converged within rate_limit_ms" do
    set(mode: :authoritative, divergences: [:d1])
    state = Runner.run_tick(FakeConverger, fresh_state())
    # First tick converged it; the returned state records last_converge.
    assert converged() == [:d1]

    # Immediately re-tick with the carried state → within the 100s window → skipped.
    Runner.run_tick(FakeConverger, state)
    assert converged() == [:d1]
  end

  test "B-1466 (OTP-03): a converge {:error, _} is an ATTEMPT — it stamps last_converge so the cooldown applies to retries" do
    # Previously the timestamp was written only on :ok, so a failing host
    # operation retried EVERY tick (and a verify/2 raise skipped the stamp).
    set(mode: :authoritative, divergences: [:d1], converge_result: {:error, :boom})
    state = Runner.run_tick(FakeConverger, fresh_state())
    assert converged() == [:d1]

    # The failure stamped the attempt → within the 100s window → skipped.
    assert Map.has_key?(state.last_converge, :d1)
    Runner.run_tick(FakeConverger, state)
    assert converged() == [:d1], "a failing converge must not hammer every tick"
  end

  test "a verify {:error, _} (converge :ok but didn't take) is escalated; the converge is still rate-limited" do
    set(mode: :authoritative, divergences: [:d1], verify_result: {:error, :did_not_take})
    state = Runner.run_tick(FakeConverger, fresh_state())
    assert converged() == [:d1]
    assert verified() == [:d1]
    # converge returned :ok, so it's recorded (rate-limited) even though verify failed.
    assert Map.has_key?(state.last_converge, :d1)
  end

  test "B-23: a surfaced divergence is recorded in this test's own sandbox" do
    set(mode: :shadow, divergences: [:d1])
    Runner.run_tick(FakeConverger, fresh_state())

    assert [%{converger: "fake", divergence_key: ":d1", mode: :shadow}] =
             OpsCenter.Domain.ConvergerDivergence
             |> Ash.read!(authorize?: false)
             |> Enum.filter(&(&1.converger == "fake"))
  end
end
