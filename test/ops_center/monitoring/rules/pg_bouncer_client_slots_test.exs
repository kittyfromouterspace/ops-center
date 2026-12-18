defmodule OpsCenter.Monitoring.Rules.PgBouncerClientSlotsTest do
  @moduledoc """
  B-1004 — the failure two existing connection rules structurally cannot see.

  `DbConnectionPressure` and `PgBouncerQueueing` watch POOL saturation
  (`cl_waiting`). Client-slot exhaustion is a different wall: the pooler will
  not accept the socket at all, and every pool can be idle while the host is at
  it. server7 sat at 964/1000 invisibly while server4 went over and 503'd
  app.example.com.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.PgBouncerClientSlots, as: Rule

  defp fact(name, opts) do
    %{
      server_name: name,
      collected_at: DateTime.utc_now(),
      pgbouncer_clients: Keyword.get(opts, :clients),
      pgbouncer_max_client_conn: Keyword.get(opts, :max),
      pgbouncer_client_pct: Keyword.get(opts, :pct)
    }
  end

  describe "severity_for/1" do
    test "quiet below the warning line" do
      assert Rule.severity_for(0) == nil
      assert Rule.severity_for(38) == nil
      assert Rule.severity_for(69) == nil
    end

    test "warning from 70%" do
      assert Rule.severity_for(70) == :warning
      assert Rule.severity_for(84) == :warning
    end

    test "critical from 85% — still well below the wall, on purpose" do
      # The leak accrued ~90 slots/day of deploys, so 85% is days of warning.
      assert Rule.severity_for(85) == :critical
      assert Rule.severity_for(96) == :critical
      assert Rule.severity_for(100) == :critical
    end

    test "a nil percentage is never a finding" do
      # No pooler, or a pooler whose limit could not be read. Unknown must read
      # as unknown, never as headroom.
      assert Rule.severity_for(nil) == nil
    end
  end

  describe "findings_from/1" do
    test "server7's real 964/1000 would have fired critical" do
      # The reading that was completely invisible on 2026-08-08.
      facts = [fact("server7", clients: 964, max: 1000, pct: 96)]

      assert [f] = Rule.findings_from(facts)
      assert f.scope_key == "server7"
      assert f.severity == :critical
      assert f.metadata["pgbouncer_clients"] == 964
      assert f.message =~ "964/1000"
      assert f.message =~ "do not raise max_client_conn"
    end

    test "today's healthy fleet is silent" do
      # Measured 2026-08-10: 388/326/1/201 against 1000.
      facts = [
        fact("server4", clients: 388, max: 1000, pct: 39),
        fact("server5", clients: 326, max: 1000, pct: 33),
        fact("server6", clients: 1, max: 1000, pct: 0),
        fact("server7", clients: 201, max: 1000, pct: 20)
      ]

      assert Rule.findings_from(facts) == []
    end

    test "a host with NO pooler is skipped, not reported as 0%" do
      # server3 is a db_voter and correctly runs no pooler. Rendering it as a
      # healthy pooler would be a false negative on a host nobody would check.
      assert Rule.findings_from([fact("server3", clients: nil, max: nil, pct: nil)]) == []
    end

    test "a pooler whose LIMIT could not be read is skipped" do
      # Counting sockets needs no privilege; reading the limit does. If the
      # Ansible-published fact file is missing, the percentage is unknowable —
      # and a guessed denominator would invent a reading.
      assert Rule.findings_from([fact("server4", clients: 900, max: nil, pct: nil)]) == []
    end

    test "each host is scoped independently" do
      facts = [
        fact("server4", clients: 900, max: 1000, pct: 90),
        fact("server5", clients: 300, max: 1000, pct: 30),
        fact("server7", clients: 750, max: 1000, pct: 75)
      ]

      findings = Rule.findings_from(facts)
      assert length(findings) == 2
      assert findings |> Enum.map(& &1.scope_key) |> Enum.sort() == ["server4", "server7"]
    end
  end

  test "notify tier — a filling pooler is a headroom warning, not a page" do
    assert Rule.route() == :notify
  end

  test "the remediation names the trap: never raise max_client_conn" do
    hint = Rule.remediation_hint()
    assert hint =~ "Do NOT raise max_client_conn"
    assert hint =~ "`SHOW POOLS` cannot diagnose"
  end
end
