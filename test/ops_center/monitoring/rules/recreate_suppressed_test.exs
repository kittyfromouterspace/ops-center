defmodule OpsCenter.Monitoring.Rules.RecreateSuppressedTest do
  @moduledoc """
  B-978. The two B-978 holds are correct refusals but not resolutions — while
  one is engaged, app-dead recovery is OFF for that host. Without this rule the
  fix would trade a VM-stopping storm for an invisible outage.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.RecreateSuppressed

  @s5 "11111111-1111-1111-1111-111111111111"
  @s4 "22222222-2222-2222-2222-222222222222"
  @names %{@s5 => "server5", @s4 => "server4"}

  defp hold(server_id, decision, project_id \\ "p") do
    %{server_id: server_id, decision: decision, project_id: project_id}
  end

  defp now, do: ~U[2026-08-07 10:20:00Z]

  describe "findings/3" do
    test "a single hold is not a finding — the gate re-evaluates every tick" do
      assert RecreateSuppressed.findings([hold(@s5, :await_reporting_path)], @names, now()) == []
    end

    test "two holds are still below the bar" do
      rows = [hold(@s5, :await_reporting_path), hold(@s5, :await_reporting_path)]
      assert RecreateSuppressed.findings(rows, @names, now()) == []
    end

    test "the 2026-08-07 shape: one dead edge silencing several projects on one host" do
      rows = [
        hold(@s5, :await_reporting_path, "blog"),
        hold(@s5, :await_reporting_path, "coding_agent"),
        hold(@s5, :await_reporting_path, "example_app")
      ]

      assert [finding] = RecreateSuppressed.findings(rows, @names, now())
      assert finding.scope_key == "server5"
      # Nothing was stopped — the gate held before any actuation.
      assert finding.severity == :warning
      assert finding.message =~ "be_ops_center"
      assert finding.metadata["projects_affected"] == 3
      assert finding.metadata["reporting_path_down"] == true
      assert finding.metadata["breaker_open"] == false
    end

    test "B-982: host-attested holds count, and say plainly that the apps answered" do
      # The server6/server7 case. There is no HAProxy socket to read there, so
      # `:await_reporting_path` can never fire — this is the only hold that will,
      # and it must still raise a finding rather than suppressing in silence.
      rows = [
        hold(@s5, :await_app_attested, "example_app_build"),
        hold(@s5, :await_app_attested, "example_app_parse"),
        hold(@s5, :await_app_attested, "blog")
      ]

      assert [finding] = RecreateSuppressed.findings(rows, @names, now())
      assert finding.severity == :warning
      assert finding.metadata["host_attested_app_alive"] == true
      assert finding.metadata["reporting_path_down"] == false
      assert finding.message =~ "ANSWERED"
    end

    test "B-982: the edge read still wins the message when both fired" do
      # "your edge has no healthy backend" names the host-level fault and is the
      # more actionable of the two; the attestation is corroboration.
      rows = [
        hold(@s5, :await_reporting_path, "blog"),
        hold(@s5, :await_app_attested, "coding_agent"),
        hold(@s5, :await_app_attested, "example_app")
      ]

      assert [finding] = RecreateSuppressed.findings(rows, @names, now())
      assert finding.message =~ "be_ops_center"
      assert finding.metadata["host_attested_app_alive"] == true
      assert finding.metadata["reporting_path_down"] == true
    end

    test "a breaker hold escalates to :critical — by then VMs were already stopped" do
      rows = [
        hold(@s5, :await_reporting_path, "blog"),
        hold(@s5, :await_recreate_breaker, "coding_agent"),
        hold(@s5, :await_recreate_breaker, "ops_center")
      ]

      assert [finding] = RecreateSuppressed.findings(rows, @names, now())
      assert finding.severity == :critical
      assert finding.metadata["breaker_open"] == true
    end

    test "holds are counted per host, and each affected host gets its own finding" do
      rows =
        List.duplicate(hold(@s5, :await_recreate_breaker), 3) ++
          List.duplicate(hold(@s4, :await_reporting_path), 3)

      assert [f4, f5] = RecreateSuppressed.findings(rows, @names, now())
      assert f4.scope_key == "server4"
      assert f5.scope_key == "server5"
    end

    test "holds spread across hosts, none reaching the bar, produce nothing" do
      rows = [
        hold(@s5, :await_reporting_path),
        hold(@s5, :await_reporting_path),
        hold(@s4, :await_reporting_path),
        hold(@s4, :await_reporting_path)
      ]

      assert RecreateSuppressed.findings(rows, @names, now()) == []
    end

    test "an unnamed host still reports, keyed by id — never silently dropped" do
      rows = List.duplicate(hold(@s5, :await_recreate_breaker), 3)
      assert [finding] = RecreateSuppressed.findings(rows, %{}, now())
      assert finding.scope_key == "server:#{@s5}"
    end
  end
end
