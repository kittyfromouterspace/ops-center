defmodule OpsCenter.Monitoring.AlertManagerLeaderRoutingTest do
  @moduledoc """
  B-1425 — findings submitted from a non-leader node must not vanish.

  `submit_findings/1` documented itself as callable "from any node; the leader
  actually processes them", but it cast to the LOCAL AlertManager and the
  handler then dropped the batch unless that node happened to be the Oban
  leader. No log, no counter — the cast succeeded and the findings were gone.

  That was survivable while Oban cron ran only on the leader. B-831 made
  whichever node dequeues do the work, which turned every leader-gated job into
  a coin flip on whether its output existed at all.

  Observed live 2026-09-08: `DependencyFreshnessCheck` logged
  "submitting 11 finding(s)" from ops_center@10.10.1.169 while the Oban leader
  was ops_center@10.10.1.214. Zero alerts were created, and the last
  `dep_vulnerable` row in the database had been resolved the previous day — so
  the board read clean while the advisories were still live.

  There is no Oban peer in the test environment (config/test.exs sets
  `testing: :manual`), so `leader_node/0` resolves to nil here. That is
  precisely the fail-closed path worth pinning: it must not raise, and it must
  not go quiet.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias OpsCenter.Monitoring.AlertManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.LeaderElection

  defp finding do
    %Finding{
      rule_module: OpsCenter.Monitoring.Rules.DepVulnerable,
      scope_key: "blog/example@1.0.0",
      severity: :warning,
      message: "test finding"
    }
  end

  test "leader_node/0 fails closed rather than raising when no peer exists" do
    # Mirrors leader?/0's contract. Returning nil is fine; blowing up in the
    # submit path is not, because that would take the calling JOB down with it.
    assert LeaderElection.leader_node() in [nil | Node.list([:this, :visible])]
  end

  test "submitting an empty batch is a no-op and says nothing" do
    log = capture_log(fn -> assert :ok = AlertManager.submit_findings([]) end)
    refute log =~ "finding(s)"
  end

  test "with no resolvable leader, findings are reported — never dropped in silence" do
    log = capture_log(fn -> AlertManager.submit_findings([finding()]) end)

    # The exact wording is not the contract; the contract is that ONE finding
    # going nowhere leaves a trace. The original bug was total silence.
    assert log =~ "finding(s)",
           "submit_findings/1 produced no log at all with no leader — this is the " <>
             "B-1425 silent-drop signature"
  end

  describe "resolve_leader/1 — the case that shipped broken" do
    # Oban.Peer.get_leader/2 returns the node name as a STRING, not a node
    # atom. The first cut of leader_node/0 passed that straight to
    # GenServer.cast({name, node}), which requires an atom and raises
    # ArgumentError. It got through because there is no Oban peer in test, so
    # every test took the nil fallback and the routing path never once ran.
    test "a string node name resolves to the real atom, not a new atom" do
      resolved = LeaderElection.resolve_leader(to_string(node()))

      assert resolved == node()
      assert is_atom(resolved), "GenServer.cast/2 requires an atom node"
    end

    test "an atom passes through unchanged" do
      assert LeaderElection.resolve_leader(node()) == node()
    end

    test "nil stays nil" do
      assert LeaderElection.resolve_leader(nil) == nil
    end

    test "a node we are not connected to resolves to nil, not a minted atom" do
      name = "ops_center_deadbeef@10.255.255.254"

      assert LeaderElection.resolve_leader(name) == nil

      # Fail closed AND do not mint atoms from a remote-supplied name.
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end

    test "an unexpected shape resolves to nil rather than raising" do
      assert LeaderElection.resolve_leader({:weird, 1}) == nil
    end
  end

  test "submit_findings/1 does not raise when there is no leader" do
    # The regression that matters operationally: DependencyFreshnessCheck calls
    # this at the end of a long job. Raising here would lose the whole run.
    assert capture_log(fn ->
             assert :ok = AlertManager.submit_findings([finding(), finding()])
           end) =~ "finding(s)"
  end
end
