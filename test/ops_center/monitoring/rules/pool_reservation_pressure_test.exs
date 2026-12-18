defmodule OpsCenter.Monitoring.Rules.PoolReservationPressureTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.PoolReservationPressure, as: Rule

  @gib 1024 * 1024 * 1024

  describe "finding/2 (pure decision core)" do
    test "quiet at or above the warning threshold (plenty of reservation headroom)" do
      assert Rule.finding("server4", {:ok, 50 * @gib}) == []
      assert Rule.finding("server4", {:ok, 10 * @gib}) == []
    end

    test "warning below 10 GiB available" do
      assert [%{severity: :warning, scope_key: "server4"} = f] =
               Rule.finding("server4", {:ok, 10 * @gib - 1})

      assert f.message =~ "available"
      assert f.metadata["available_bytes"] == 10 * @gib - 1
    end

    test "critical below 3 GiB available" do
      assert [%{severity: :critical, scope_key: "server5"}] =
               Rule.finding("server5", {:ok, 2 * @gib})
    end

    test "boundary: exactly 3 GiB is still warning, not critical" do
      assert [%{severity: :warning}] = Rule.finding("server4", {:ok, 3 * @gib})
    end

    test ":unknown (fusebox unreachable / non-ZFS host) emits nothing — FuseboxPeerUnreachable owns that" do
      assert Rule.finding("server4", :unknown) == []
    end
  end

  describe "rule metadata" do
    test "notify route with a runbook and a remediation hint" do
      assert Rule.route() == :notify
      assert Rule.runbook_path() == "pool-reservation-pressure.md"
      assert Rule.remediation_hint() =~ "golden"
    end
  end
end
