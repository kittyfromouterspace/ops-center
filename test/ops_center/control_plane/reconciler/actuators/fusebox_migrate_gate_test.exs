defmodule OpsCenter.ControlPlane.Reconciler.Actuators.FuseboxMigrateGateTest do
  @moduledoc """
  B-445 §C9: migrate once per version, not once per VM.

  ## What this is protecting

  `app_migrate` is the deploy bottleneck. Measured in prod 2026-07-28 with the
  §C9 spans, a blog VM start was:

      app_migrate  89.0s   |  everything else combined ~33s  |  start_app 122.0s

  and blog reported `migrations_pending = 0`. The 89s bought nothing —
  `bin/migrate` cold-boots a whole separate BEAM to find there is nothing to
  apply. All six example_app placements share one database, so a example_app deploy
  pays it six times: ~9 minutes of duplication.

  ## Why the tests lean on the UNSAFE direction

  Skipping migrations is only ever an optimisation. Skipping when the schema is
  NOT migrated boots the app against the wrong database — a data-correctness
  failure, not a slow deploy. So every ambiguous case must resolve to "migrate
  anyway", and that is what most of these assert.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: Actuator

  @me_server "srv-4"
  @me_placement "default"

  defp replica(overrides) do
    Map.merge(
      %{server_id: "srv-5", placement_name: "default", health: :ok, migrations_pending: 0},
      Map.new(overrides)
    )
  end

  defp proves?(replicas), do: Actuator.peer_proves_migrated?(replicas, @me_server, @me_placement)

  describe "a peer proves the version's migrations ran" do
    test "a healthy peer on another server proves it" do
      assert proves?([replica([])])
    end

    test "a healthy peer in another PLACEMENT on the same host proves it" do
      # example_app co-locates web + ingest on server4 against one database, so a
      # healthy sibling placement is just as good a proof as another host.
      assert proves?([replica(server_id: @me_server, placement_name: "ingest")])
    end

    test "one healthy peer among unhealthy ones is enough" do
      assert proves?([
               replica(health: :down),
               replica(server_id: "srv-6", health: :ok),
               replica(server_id: "srv-7", health: :unknown)
             ])
    end
  end

  describe "everything ambiguous migrates" do
    test "no peers at all — the first VM of a version must migrate" do
      refute proves?([])
    end

    test "the only row is THIS replica's own predecessor" do
      # Same server AND same placement: the row about to be replaced. It says
      # nothing about whether the INCOMING version's migrations ran.
      refute proves?([replica(server_id: @me_server, placement_name: @me_placement)])
    end

    test "a peer on the target version but not healthy proves nothing" do
      # A VM can be observed on version V and still have failed its migration —
      # health is the evidence that it booted against the resulting schema.
      for bad <- [:down, :degraded, :unknown, :divergent, nil] do
        refute proves?([replica(health: bad)]),
               "health=#{inspect(bad)} must not authorise skipping migrations"
      end
    end

    test "several predecessors and no genuine peer still migrates" do
      refute proves?([
               replica(server_id: @me_server, placement_name: @me_placement),
               replica(server_id: @me_server, placement_name: @me_placement, health: :down)
             ])
    end
  end

  describe "the rule is asymmetric by construction" do
    test "any single healthy peer flips it, but no number of unhealthy ones does" do
      unhealthy = for i <- 1..20, do: replica(server_id: "srv-#{i}", health: :down)
      refute proves?(unhealthy)
      assert proves?([replica(server_id: "srv-99", health: :ok) | unhealthy])
    end
  end

  describe "health alone is not proof — migrations_pending is" do
    test "a healthy peer with migrations OUTSTANDING does not authorise a skip" do
      # An app can boot and serve with migrations pending — blog carried
      # schema_migrations_lagging for weeks while answering 200. So "healthy on
      # version V" does NOT imply "V's migrations ran".
      refute proves?([replica(health: :ok, migrations_pending: 3)])
    end

    test "an unknown (nil) migrations_pending never authorises a skip" do
      # nil means the app does not report it — unknown, not zero.
      refute proves?([replica(health: :ok, migrations_pending: nil)])
    end

    test "a peer missing the key entirely never authorises a skip" do
      bare = %{server_id: "srv-9", placement_name: "default", health: :ok}
      refute proves?([bare])
    end

    test "both conditions together do authorise it" do
      assert proves?([replica(health: :ok, migrations_pending: 0)])
    end
  end
end
