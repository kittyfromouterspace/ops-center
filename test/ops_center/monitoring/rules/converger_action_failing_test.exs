defmodule OpsCenter.Monitoring.Rules.ConvergerActionFailingTest do
  @moduledoc """
  B-2525: an authoritative converger whose action keeps failing must be visible.
  Fixture = the 2026-11-07 PatroniMember row: server5 absent from the DCS, the
  restart refused by sudo.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.ConvergerActionFailing, as: Rule

  @now ~U[2026-11-07 07:00:00Z]

  defp row(overrides) do
    Map.merge(
      %{
        converger: "patroni_member",
        divergence_key: "{:patroni_member, \"server5\"}",
        mode: :authoritative,
        summary: "server5 absent from the Patroni DCS",
        first_seen_at: ~U[2026-11-07 05:17:00Z],
        last_seen_at: DateTime.shift(@now, minute: -1),
        converge_attempted_at: ~U[2026-11-07 05:19:21Z],
        converge_outcome: :error,
        converge_error: "{:restart_failed, {:error, {:systemctl_failed, 1, \"sudo: a password is required\\n\"}}}"
      },
      Map.new(overrides)
    )
  end

  test "the Nov 7 row pages critical and carries the sudo error" do
    assert [finding] = Rule.findings_for([row([])], @now)

    assert finding.severity == :critical
    assert finding.scope_key == "patroni_member:{:patroni_member, \"server5\"}"
    assert finding.message =~ "patroni_member failed to heal server5 absent from the Patroni DCS"
    assert finding.message =~ "sudo: a password is required"
    assert finding.metadata["converge_outcome"] == "error"
  end

  test "a fresh failure is a warning until it has been open 30 minutes" do
    young = row(first_seen_at: DateTime.shift(@now, minute: -5))

    assert [%{severity: :warning}] = Rule.findings_for([young], @now)
  end

  test "verify_failed counts as failing" do
    assert [_] = Rule.findings_for([row(converge_outcome: :verify_failed)], @now)
  end

  test "a successful or never-attempted converge is not a finding" do
    assert Rule.findings_for([row(converge_outcome: :ok), row(converge_outcome: nil)], @now) == []
  end

  test "shadow-mode rows are not failures: nothing was attempted" do
    assert Rule.findings_for([row(mode: :shadow)], @now) == []
  end

  test "a row the recorder stopped updating is ignored, not paged" do
    stale = row(last_seen_at: DateTime.shift(@now, minute: -11))

    assert Rule.findings_for([stale], @now) == []
  end
end
