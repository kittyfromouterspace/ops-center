defmodule OpsCenter.Monitoring.Rules.VmOomKilledTest do
  @moduledoc """
  B-1044 — alert on the DELTA of `cgroup_oom_kill`, not its value.

  The reset case is the whole point. The counter lives in the VM's cgroup and
  zeroes on every restart, so a `latest - earliest` subtraction goes negative
  across a restart and silently swallows real kills — and "OOM, die, restart,
  OOM again" is precisely the sequence that matters most.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.VmOomKilled

  defp sample(kills, seconds_ago, opts \\ []) do
    %{
      project_id: Keyword.get(opts, :project_id, "p1"),
      server_id: Keyword.get(opts, :server_id, "s4-id"),
      cgroup_oom_kill: kills,
      cgroup_mem_peak_mb: Keyword.get(opts, :peak_mb, 4096),
      inserted_at: DateTime.shift(DateTime.utc_now(), second: -seconds_ago)
    }
  end

  defp slugs, do: %{"p1" => "example_app", "p2" => "other_app"}
  defp names, do: %{"s4-id" => "server4", "s5-id" => "server5"}

  describe "increase_across/1 — the correctness core" do
    test "a flat counter is no kills, however large" do
      assert VmOomKilled.increase_across([sample(41, 600), sample(41, 300), sample(41, 0)]) == 0
    end

    test "a rise counts the difference, not the total" do
      assert VmOomKilled.increase_across([sample(41, 600), sample(44, 0)]) == 3
    end

    test "a RESET counts the post-restart value as new kills" do
      # 41 kills, VM restarts into a fresh cgroup, then 2 more.
      assert VmOomKilled.increase_across([sample(41, 600), sample(2, 0)]) == 2
    end

    test "a reset to zero with no further kills is silent" do
      assert VmOomKilled.increase_across([sample(41, 600), sample(0, 0)]) == 0
    end

    test "OOM → restart → OOM again is fully counted, not swallowed" do
      rows = [sample(5, 900), sample(7, 700), sample(0, 500), sample(3, 200)]
      # +2 before the restart, then 3 after it.
      assert VmOomKilled.increase_across(rows) == 5
    end

    test "samples are ordered by time, not by list position" do
      rows = [sample(9, 0), sample(4, 600), sample(6, 300)]
      assert VmOomKilled.increase_across(rows) == 5
    end

    test "a nil counter is treated as zero rather than crashing the tick" do
      assert VmOomKilled.increase_across([sample(nil, 600), sample(2, 0)]) == 2
    end

    test "a single sample cannot establish an increase" do
      assert VmOomKilled.increase_across([sample(99, 0)]) == 0
    end
  end

  describe "findings_from/3" do
    test "a VM that killed something produces one critical finding" do
      rows = [sample(0, 600), sample(2, 0)]

      assert [f] = VmOomKilled.findings_from(rows, slugs(), names())
      assert f.scope_key == "example_app/server4"
      assert f.severity == :critical
      assert f.message =~ "2 process(es) OOM-killed"
      assert f.message =~ "not a headroom warning"
      assert f.metadata["oom_kills_in_window"] == 2
      assert f.metadata["cgroup_mem_peak_mb"] == 4096
    end

    test "a quiet VM produces nothing" do
      assert VmOomKilled.findings_from([sample(3, 600), sample(3, 0)], slugs(), names()) == []
    end

    test "replicas are scoped per (project, server) and reported independently" do
      rows = [
        sample(0, 600),
        sample(1, 0),
        sample(0, 600, project_id: "p2", server_id: "s5-id"),
        sample(4, 0, project_id: "p2", server_id: "s5-id")
      ]

      findings = VmOomKilled.findings_from(rows, slugs(), names())
      assert length(findings) == 2
      scopes = findings |> Enum.map(& &1.scope_key) |> Enum.sort()
      assert scopes == ["example_app/server4", "other_app/server5"]
    end

    test "one VM's kills do not leak into a co-located VM on the same host" do
      rows = [
        sample(0, 600),
        sample(5, 0),
        sample(2, 600, project_id: "p2"),
        sample(2, 0, project_id: "p2")
      ]

      assert [f] = VmOomKilled.findings_from(rows, slugs(), names())
      assert f.scope_key == "example_app/server4"
    end

    test "no samples → no findings" do
      assert VmOomKilled.findings_from([], slugs(), names()) == []
    end
  end

  test "pages, unlike swap occupancy" do
    assert VmOomKilled.route() == :page
  end
end
