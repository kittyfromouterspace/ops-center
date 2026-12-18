defmodule OpsCenter.Monitoring.Rules.SchemaMigrationsLaggingTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.SchemaMigrationsLagging

  @now ~U[2026-06-07 12:00:00Z]

  defp replica(overrides) do
    Map.merge(
      %{
        project_id: "p1",
        server_id: "s1",
        migrations_pending: 6,
        health: :ok,
        observed_version: "57d21ab2c6d4aaaa",
        last_heartbeat_at: DateTime.shift(@now, second: -5)
      },
      Map.new(overrides)
    )
  end

  @slugs %{"p1" => "cafemanager"}
  @names %{"s1" => "server1"}

  describe "skip?/2" do
    test "skips nil migrations_pending (not reported — old lib / non-Ecto app)" do
      assert SchemaMigrationsLagging.skip?(replica(migrations_pending: nil), @now)
    end

    test "skips zero pending" do
      assert SchemaMigrationsLagging.skip?(replica(migrations_pending: 0), @now)
    end

    test "skips non-serving health states (down/missing/unknown)" do
      for h <- [:down, :missing, :unknown] do
        assert SchemaMigrationsLagging.skip?(replica(health: h), @now)
      end
    end

    test "skips stale heartbeats — an old report says nothing about the current release" do
      stale = replica(last_heartbeat_at: DateTime.shift(@now, minute: -5))
      assert SchemaMigrationsLagging.skip?(stale, @now)
    end

    test "does not skip a fresh, healthy, lagging replica" do
      refute SchemaMigrationsLagging.skip?(replica([]), @now)
    end
  end

  describe "findings/4" do
    test "fires per-replica for a sustained lag (the 2026-06-06 cafemanager class)" do
      assert [%Finding{} = f] =
               SchemaMigrationsLagging.findings([replica([])], @slugs, @names, MapSet.new())

      assert f.scope_key == "cafemanager/server1"
      assert f.severity == :warning
      assert f.message =~ "6 un-run DB migration(s)"
      assert f.metadata["migrations_pending"] == 6
      assert f.metadata["project_slug"] == "cafemanager"
    end

    test "quiet while a swap is in flight or just ended (the normal start_app → migrate gap)" do
      in_swap = MapSet.new([{"p1", "s1"}])

      assert [] = SchemaMigrationsLagging.findings([replica([])], @slugs, @names, in_swap)
    end

    test "two lagging replicas of one project get separate scope keys" do
      reps = [replica([]), replica(server_id: "s2")]
      names = Map.put(@names, "s2", "server2")

      assert [a, b] = SchemaMigrationsLagging.findings(reps, @slugs, names, MapSet.new())

      assert Enum.sort([a.scope_key, b.scope_key]) == [
               "cafemanager/server1",
               "cafemanager/server2"
             ]
    end
  end
end
