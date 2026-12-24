defmodule OpsCenter.Monitoring.Rules.AppHeartbeatStaleTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.AppHeartbeatStale, as: Rule

  @now ~U[2026-06-23 12:00:00Z]

  defp replica(opts) do
    %{
      project_id: opts[:project_id] || "p1",
      server_id: opts[:server_id] || "s1",
      health: Keyword.get(opts, :health, :ok),
      observed_version: Keyword.get(opts, :observed_version, "art-v1"),
      app_last_heartbeat_at: Keyword.get(opts, :app_last_heartbeat_at, DateTime.shift(@now, minute: -15)),
      # B-654: the app's own liveness self-report. Default nil (never posted a status
      # → judged on the clock, the pre-B-654 behavior).
      app_status: opts[:app_status],
      app_probe_status: opts[:probe],
      app_probe_at: opts[:probe_at],
      metadata: opts[:metadata] || %{"server_name" => "server4"}
    }
  end

  # B-699: the predicate now takes each replica's EFFECTIVE desired version, keyed
  # by {project_id, server_id, placement_name} — resolved in evaluate/0 via
  # Placements.version/4 so a version_pinned placement is judged against its OWN
  # pin rather than the project-level intent.
  defp desired(opts \\ []) do
    %{{"p1", "s1", "default"} => opts[:desired_version] || "art-v1"}
  end

  describe "app_dead?/3" do
    test "true: kernel-up, pump ok, version-converged, in-VM clock stale past threshold" do
      assert Rule.app_dead?(replica([]), desired(), @now)
    end

    test "false when the in-VM clock is fresh" do
      rep = replica(app_last_heartbeat_at: DateTime.shift(@now, second: -10))
      refute Rule.app_dead?(rep, desired(), @now)
    end

    test "false for a pump-only replica (nil app clock) — never app-dead here" do
      refute Rule.app_dead?(replica(app_last_heartbeat_at: nil), desired(), @now)
    end

    test "false when the VM is genuinely down (health != :ok) — AllReplicasDown owns that" do
      refute Rule.app_dead?(replica(health: :down), desired(), @now)
    end

    test "false when version-drifting (observed != desired) — a deploy, not app-death" do
      refute Rule.app_dead?(replica(observed_version: "art-v0"), desired(), @now)
    end

    test "false when there is no intent for the project" do
      refute Rule.app_dead?(replica(project_id: "ghost"), desired(), @now)
    end

    test "boundary: exactly at the threshold is not yet stale" do
      rep = replica(app_last_heartbeat_at: DateTime.shift(@now, minute: -5))
      refute Rule.app_dead?(rep, desired(), @now)
    end

    test "B-654: false when the app self-reports healthy (app_status=ok) despite a stale clock" do
      # A busy indexer goes heartbeat-quiet during a long index/parse job while
      # reporting app_status \"ok\" — busy, not dead. Must not page.
      refute Rule.app_dead?(replica(app_status: "ok"), desired(), @now)
    end

    test "B-654: still flagged when a stale-clock app self-reports NOT healthy (degraded)" do
      assert Rule.app_dead?(replica(app_status: "degraded"), desired(), @now)
    end

    test "B-1546: a frozen app_status=ok with IDLE host CPU is flagged — a killed app can't report degraded" do
      cpu = %{{"p1", "s1", "default"} => 0.04}
      assert Rule.app_dead?(replica(app_status: "ok"), desired(), @now, cpu)
    end

    test "B-1546: app_status=ok with BUSY host CPU stays exempt (B-654's busy indexer)" do
      cpu = %{{"p1", "s1", "default"} => 2.6}
      refute Rule.app_dead?(replica(app_status: "ok"), desired(), @now, cpu)
    end

    test "B-1546: no CPU evidence keeps the B-654 exemption" do
      refute Rule.app_dead?(replica(app_status: "ok"), desired(), @now, %{
               {"p1", "s1", "default"} => nil
             })
    end

    test "B-699: a version_pinned placement is judged against its OWN pin, not the project's" do
      # example_app's `build` placement is pinned to an older artifact while the
      # project's intent rolls ahead. Comparing against the project-level
      # desired_version could never match, so the rule was structurally blind to
      # every pinned placement — the sole indexer crash-looped ~12 h unseen.
      pinned =
        [observed_version: "art-pinned-v0"]
        |> replica()
        |> Map.put(:placement_name, "build")

      effective = %{{"p1", "s1", "build"} => "art-pinned-v0"}

      assert Rule.app_dead?(pinned, effective, @now)
    end

    test "B-699: a replica genuinely mid-deploy against its own pin is still exempt" do
      rolling =
        [observed_version: "art-v0"]
        |> replica()
        |> Map.put(:placement_name, "build")

      effective = %{{"p1", "s1", "build"} => "art-v1"}

      refute Rule.app_dead?(rolling, effective, @now)
    end

    test "B-699: replica_key/1 defaults a nil placement to \"default\"" do
      assert [] |> replica() |> Map.put(:placement_name, nil) |> Rule.replica_key() ==
               {"p1", "s1", "default"}
    end
  end

  describe "findings/6" do
    defp project_by_id, do: %{"p1" => %{id: "p1", slug: "app_c"}}

    test ":critical when ALL of a project's replicas are app-dead" do
      dead = [replica(server_id: "s4"), replica(server_id: "s5")]

      assert [%{severity: :critical, scope_key: "app_c"} = f] =
               Rule.findings(
                 dead,
                 %{"p1" => 2},
                 project_by_id(),
                 MapSet.new(),
                 MapSet.new(),
                 @now
               )

      assert f.metadata["all_replicas_dead"] == true
      assert f.metadata["dead_count"] == 2
    end

    test ":warning when only some replicas are app-dead (a peer still serves)" do
      dead = [replica(server_id: "s4")]

      assert [%{severity: :warning} = f] =
               Rule.findings(
                 dead,
                 %{"p1" => 2},
                 project_by_id(),
                 MapSet.new(),
                 MapSet.new(),
                 @now
               )

      assert f.metadata["all_replicas_dead"] == false
    end

    test "one finding per project (not per replica)" do
      dead = [replica(server_id: "s4"), replica(server_id: "s5")]

      assert [_only] =
               Rule.findings(
                 dead,
                 %{"p1" => 2},
                 project_by_id(),
                 MapSet.new(),
                 MapSet.new(),
                 @now
               )
    end

    test "quiet for a paused project" do
      dead = [replica([])]

      assert [] =
               Rule.findings(
                 dead,
                 %{"p1" => 1},
                 project_by_id(),
                 MapSet.new(["p1"]),
                 MapSet.new(),
                 @now
               )
    end

    test "quiet for a project mid-deploy" do
      dead = [replica([])]

      assert [] =
               Rule.findings(
                 dead,
                 %{"p1" => 1},
                 project_by_id(),
                 MapSet.new(),
                 MapSet.new(["p1"]),
                 @now
               )
    end

    # B-2334, 2026-10-27: a build that never boots makes the reconciler swap and
    # roll back in a loop, so a swap is always open. That must not hide a dead
    # app for hours.
    test "a deploy no longer exempts an app dead for over 30 minutes" do
      dead = [replica(app_last_heartbeat_at: DateTime.shift(@now, hour: -5))]

      assert [f] =
               Rule.findings(
                 dead,
                 %{"p1" => 2},
                 project_by_id(),
                 MapSet.new(),
                 MapSet.new(["p1"]),
                 @now
               )

      assert f.severity == :warning
    end

    test "quiet for an unknown project (no project row)" do
      dead = [replica([])]
      assert [] = Rule.findings(dead, %{"p1" => 1}, %{}, MapSet.new(), MapSet.new(), @now)
    end
  end

  describe "B-38: an app that never reported" do
    defp never(opts), do: replica(Keyword.merge([app_last_heartbeat_at: nil], opts))

    test "a fresh no_ip probe makes it app-dead" do
      assert Rule.app_dead?(
               never(probe: "no_ip", probe_at: DateTime.shift(@now, second: -30)),
               desired(),
               @now
             )
    end

    test "a fresh http_error probe makes it app-dead" do
      assert Rule.app_dead?(
               never(probe: "http_error", probe_at: DateTime.shift(@now, second: -30)),
               desired(),
               @now
             )
    end

    test "unreachable alone is not app-dead: a worker without a listener reads that way" do
      refute Rule.app_dead?(
               never(probe: "unreachable", probe_at: DateTime.shift(@now, second: -30)),
               desired(),
               @now
             )
    end

    test "a stale probe reading or an ok probe is not app-dead" do
      refute Rule.app_dead?(
               never(probe: "no_ip", probe_at: DateTime.shift(@now, minute: -10)),
               desired(),
               @now
             )

      refute Rule.app_dead?(
               never(probe: "ok", probe_at: DateTime.shift(@now, second: -30)),
               desired(),
               @now
             )

      refute Rule.app_dead?(never([]), desired(), @now)
    end

    test "not while the VM is down or the version drifts" do
      probe = [probe: "no_ip", probe_at: DateTime.shift(@now, second: -30)]
      refute Rule.app_dead?(never([health: :down] ++ probe), desired(), @now)
      refute Rule.app_dead?(never(probe), desired(desired_version: "art-v2"), @now)
    end

    test "findings name the probe and are quiet mid-deploy" do
      dead = [never(probe: "no_ip", probe_at: DateTime.shift(@now, second: -30))]
      projects = %{"p1" => %{id: "p1", slug: "app_c"}}

      assert [f] = Rule.findings(dead, %{"p1" => 2}, projects, MapSet.new(), MapSet.new(), @now)
      assert f.severity == :warning
      assert f.message =~ "never reported"
      assert f.message =~ "no_ip"

      assert [] ==
               Rule.findings(dead, %{"p1" => 2}, projects, MapSet.new(), MapSet.new(["p1"]), @now)
    end
  end

  describe "rule metadata" do
    test "notify route with a runbook" do
      assert Rule.route() == :notify
      assert Rule.runbook_path() == "app-heartbeat-stale.md"
    end
  end
end
