defmodule OpsCenter.Jobs.BootTokenRefresherTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.BootTokenRefresher

  @now ~U[2026-06-04 12:00:00Z]

  # select_refreshes/3 is pure — feed it plain token shapes and a
  # `vm_name => present?` map without touching the DB or a cluster.
  defp token(vm_name, secs_to_expiry) do
    %{vm_name: vm_name, expires_at: DateTime.shift(@now, second: secs_to_expiry)}
  end

  describe "refreshable_replica?/2 (gate on this replica's own in-VM app heartbeat)" do
    defp replica(fields) do
      Map.merge(
        %{
          vm_name: "blog-abc123",
          project_id: "proj-blog",
          health: :down,
          last_heartbeat_at: @now,
          app_last_heartbeat_at: nil
        },
        fields
      )
    end

    test "present + app never beat (nil clock) → refresh (the never-bootstrapped case)" do
      assert BootTokenRefresher.refreshable_replica?(replica(%{}), @now)
    end

    test "present + app beating now → SKIP (B-105: no token churn)" do
      refute BootTokenRefresher.refreshable_replica?(
               replica(%{app_last_heartbeat_at: @now}),
               @now
             )
    end

    test "B-246: a pump-masked health :ok does NOT suppress refresh when the app isn't beating" do
      # The crash-loop case: the host pump stamps ReplicaState.health :ok for the
      # kernel-running VM, but the app inside never beats. The original
      # `not healthy?` gate skipped this and wedged blog for 8.5 h.
      assert BootTokenRefresher.refreshable_replica?(
               replica(%{health: :ok, project_id: "proj-crashloop"}),
               @now
             )
    end

    test "app beat once but has gone stale (crash-loop after a good boot) → refresh" do
      stale_app = DateTime.shift(@now, hour: -1)

      assert BootTokenRefresher.refreshable_replica?(
               replica(%{health: :ok, app_last_heartbeat_at: stale_app}),
               @now
             )
    end

    test "B-697: a wedged replica is refreshed even while a sibling serves the same project" do
      # The per-project /health gate used to mark the whole project "serving" and
      # suppress this refresh — how example_app's server6 `compute` placement stayed
      # in a 401 boot loop while server4/5/7 served happily. The gate is now
      # per-replica, so this replica is judged on its own (absent) app pulse.
      wedged = replica(%{vm_name: "example-app-compute-cb8ee91b136b", health: :ok})

      assert BootTokenRefresher.refreshable_replica?(wedged, @now)
    end

    test "absent (stale heartbeat) → skip regardless" do
      stale = DateTime.shift(@now, second: -10_000)

      refute BootTokenRefresher.refreshable_replica?(
               replica(%{last_heartbeat_at: stale}),
               @now
             )
    end

    test "no vm_name → skip" do
      refute BootTokenRefresher.refreshable_replica?(replica(%{vm_name: ""}), @now)
    end
  end

  describe "select_refreshes/3" do
    test "selects a present VM's token that is near expiry" do
      tokens = [token("blog-abc123", 100)]

      assert [%{vm_name: "blog-abc123"}] =
               BootTokenRefresher.select_refreshes(tokens, %{"blog-abc123" => true}, @now)
    end

    test "selects an already-expired token (negative remaining)" do
      tokens = [token("blog-abc123", -30)]
      assert [_] = BootTokenRefresher.select_refreshes(tokens, %{"blog-abc123" => true}, @now)
    end

    test "skips a token with plenty of validity left" do
      tokens = [token("blog-abc123", 280)]
      assert [] = BootTokenRefresher.select_refreshes(tokens, %{"blog-abc123" => true}, @now)
    end

    test "skips a near-expiry token whose VM is not present" do
      tokens = [token("blog-abc123", 100)]
      assert [] = BootTokenRefresher.select_refreshes(tokens, %{}, @now)
    end

    test "selects only the present, near-expiry tokens from a mixed batch" do
      tokens = [
        token("present-near", 60),
        token("present-fresh", 290),
        token("absent-near", 60)
      ]

      present = %{"present-near" => true, "present-fresh" => true}

      assert [%{vm_name: "present-near"}] =
               BootTokenRefresher.select_refreshes(tokens, present, @now)
    end
  end

  describe "select_mints/4 (B-339: a VM with no token row at all)" do
    @servers %{"s4" => "server4", "s5" => "server5"}

    defp dead_app(fields) do
      Map.merge(
        %{
          vm_name: "blog-bb21fe01dab4",
          server_id: "s4",
          project_id: "proj-blog",
          observed_version: String.duplicate("b", 64),
          observed_config_hash: "cfg",
          placement_name: "default",
          health: :ok,
          last_heartbeat_at: @now,
          app_last_heartbeat_at: DateTime.shift(@now, minute: -10)
        },
        fields
      )
    end

    test "an app that was up, is now dead, and has no token row → mint (the 2026-09-14 pruner shape)" do
      assert [%{vm_name: "blog-bb21fe01dab4"}] =
               BootTokenRefresher.select_mints([dead_app(%{})], MapSet.new(), @servers, @now)
    end

    test "any token row for that VM → skip (rotation or the delivery row already covers it)" do
      keys = MapSet.new([{"server4", "blog-bb21fe01dab4"}])
      assert [] = BootTokenRefresher.select_mints([dead_app(%{})], keys, @servers, @now)
    end

    test "the same vm_name's row on a DIFFERENT server does not count" do
      keys = MapSet.new([{"server5", "blog-bb21fe01dab4"}])
      assert [_] = BootTokenRefresher.select_mints([dead_app(%{})], keys, @servers, @now)
    end

    test "app alive → skip (never mint a bearer for a VM that isn't trying to boot)" do
      alive = dead_app(%{app_last_heartbeat_at: @now})
      assert [] = BootTokenRefresher.select_mints([alive], MapSet.new(), @servers, @now)
    end

    test "never posted an in-VM heartbeat (pump-only, e.g. fusebox@) → skip" do
      pump_only = dead_app(%{vm_name: "fusebox@10.80.4.1", app_last_heartbeat_at: nil})
      assert [] = BootTokenRefresher.select_mints([pump_only], MapSet.new(), @servers, @now)
    end

    test "VM not present (stale pump) → skip" do
      gone = dead_app(%{last_heartbeat_at: DateTime.shift(@now, second: -10_000)})
      assert [] = BootTokenRefresher.select_mints([gone], MapSet.new(), @servers, @now)
    end

    test "unknown server or no observed version → skip" do
      assert [] =
               BootTokenRefresher.select_mints(
                 [dead_app(%{server_id: "ghost"})],
                 MapSet.new(),
                 @servers,
                 @now
               )

      assert [] =
               BootTokenRefresher.select_mints(
                 [dead_app(%{observed_version: nil})],
                 MapSet.new(),
                 @servers,
                 @now
               )
    end
  end
end
