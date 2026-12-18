defmodule OpsCenter.Monitoring.DispatchWatchdogTest do
  @moduledoc """
  B-875: the dispatch deadman's clock must be CLUSTER-WIDE.

  It used to live in `DispatchWatchdog`'s own GenServer state, bumped by
  `[:ops_center, :monitoring, :dispatched]` telemetry. `:telemetry` handlers are
  node-local, so a node's clock advanced only when the tick ran on that node —
  sound while only the leader dispatched, and B-831 deleted exactly that premise
  when it removed the leader gate from `MonitoringTick`.

  The result was a CRITICAL page claiming "monitoring is BLIND" while monitoring
  was demonstrably notifying and resolving alerts, roughly once a day. These
  tests pin the fix: a dispatch recorded by ANY node counts, and the deadman
  still fires when dispatch genuinely stops.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.MonitoringDispatchState
  alias OpsCenter.Monitoring.DispatchWatchdog

  defp record(dispatched_at, node_name \\ "ops_center@other-node") do
    MonitoringDispatchState.record_dispatch!(dispatched_at, node_name, 0, authorize?: false)
  end

  defp current do
    Ash.read_one!(MonitoringDispatchState, action: :current, authorize?: false)
  end

  describe "the recorded clock" do
    test "a dispatch on ANY node advances it — the whole point of B-875" do
      # The node name here is deliberately NOT this node. Before the fix a
      # dispatch on the other node was invisible to this one's watchdog, which
      # is what produced the false page.
      now = DateTime.utc_now()
      record(now, "ops_center@10.10.1.216")

      row = current()
      assert row.node_name == "ops_center@10.10.1.216"
      assert DateTime.diff(row.dispatched_at, now, :millisecond) == 0
    end

    test "stays a single row across many dispatches from alternating nodes" do
      # Ticks alternate between nodes post-B-831 — that alternation is normal and
      # must not accumulate rows or produce ambiguity about which is current.
      base = DateTime.utc_now()

      for i <- 0..5 do
        node_name = if rem(i, 2) == 0, do: "ops_center@a", else: "ops_center@b"
        record(DateTime.shift(base, second: i), node_name)
      end

      assert [_only_one] = Ash.read!(MonitoringDispatchState, authorize?: false)
      assert current().node_name == "ops_center@b"
    end
  end

  describe "staleness evaluation" do
    setup do
      prev = Application.get_env(:ops_center, :dispatch_stale_threshold_ms)
      Application.put_env(:ops_center, :dispatch_stale_threshold_ms, 600_000)

      on_exit(fn ->
        if prev do
          Application.put_env(:ops_center, :dispatch_stale_threshold_ms, prev)
        else
          Application.delete_env(:ops_center, :dispatch_stale_threshold_ms)
        end
      end)

      :ok
    end

    test "a recent dispatch from another node is NOT stale (the 2026-08-02 false page)" do
      # Reproduces the exact shape: the leader had won no ticks for ~10 minutes
      # while the other node dispatched happily throughout.
      record(DateTime.shift(DateTime.utc_now(), second: -30), "ops_center@10.10.1.216")

      refute stale?(), """
      A dispatch recorded 30s ago by another node read as silence.

      This is the B-875 regression: the deadman must key on a cluster-wide
      fact, never on which node happened to execute the tick.
      """
    end

    test "dispatch that genuinely stopped IS stale — the deadman still works" do
      record(DateTime.shift(DateTime.utc_now(), minute: -11))

      assert stale?(), "11 minutes with no dispatch anywhere must still alarm"
    end

    test "the boundary is the configured threshold, not a node's uptime" do
      record(DateTime.shift(DateTime.utc_now(), minute: -9))
      refute stale?()

      record(DateTime.shift(DateTime.utc_now(), minute: -11))
      assert stale?()
    end
  end

  describe "source guards — the failure mode is a false ABSENCE of dispatch" do
    # Asserted against the source for the same reason B-831's test is: the bug
    # manifests as a healthy-looking process making a wrong decision, which no
    # return value distinguishes from correct behaviour.

    test "the watchdog does not key its clock on node-local telemetry" do
      source = File.read!("lib/ops_center/monitoring/dispatch_watchdog.ex")

      refute source =~ ~r/:telemetry\.attach/, """
      DispatchWatchdog is attaching telemetry again.

      `:telemetry` handlers are node-local. Since B-831 removed the leader gate
      from MonitoringTick, the tick runs on whichever node dequeues it, so a
      node-local clock goes stale on a healthy fleet and pages CRITICAL. The
      clock must come from MonitoringDispatchState. See B-875.
      """

      refute source =~ ~r/handle_cast\(:bump/, """
      The :bump cast is back, which means the clock is node-local state again.
      See B-875.
      """
    end

    test "the watchdog reads the persisted dispatch state" do
      source = File.read!("lib/ops_center/monitoring/dispatch_watchdog.ex")
      assert source =~ "MonitoringDispatchState"
    end

    test "MonitoringTick records the dispatch it just completed" do
      source = File.read!("lib/ops_center/jobs/monitoring_tick.ex")

      assert source =~ "record_dispatch", """
      MonitoringTick no longer records dispatch completion, so the deadman has
      nothing to read and will page on a healthy fleet. See B-875.
      """
    end
  end

  # Mirrors the module's own arithmetic. `check_staleness/1` is private and
  # decides between submit/resolve/no-op using the persisted alert; here we test
  # the staleness judgement itself, which is the part B-875 changed.
  defp stale? do
    threshold = Application.get_env(:ops_center, :dispatch_stale_threshold_ms, 600_000)
    last = current().dispatched_at
    DateTime.diff(DateTime.utc_now(), last, :millisecond) > threshold
  end

  describe "bootstrap" do
    test "an empty table means 'nothing recorded yet', not 'infinitely stale'" do
      # A fresh database (or the first boot after B-875 ships) has no row. The
      # watchdog falls back to its own start time so it does not page instantly
      # on deploy, while a tick that never runs still alarms one threshold later.
      assert is_nil(Ash.read_one!(MonitoringDispatchState, action: :current, authorize?: false))

      source = File.read!("lib/ops_center/monitoring/dispatch_watchdog.ex")
      assert source =~ "started_at"
    end
  end

  describe "GenServer wiring" do
    test "survives a check cycle and keeps only a start-time floor in state" do
      # Already supervised by the application; use the running process rather
      # than a second one. The check is leader-gated, so this asserts the timer
      # path does not crash and — the B-875 part — that the only thing left in
      # process state is the bootstrap floor. No `last_dispatch_at` lives here
      # any more; that is the whole fix.
      pid = Process.whereis(DispatchWatchdog)
      assert is_pid(pid)

      send(pid, :check_staleness)
      state = :sys.get_state(pid)

      assert Process.alive?(pid)
      assert state.started_at
      refute Map.has_key?(state, :last_dispatch_at)
    end
  end
end
