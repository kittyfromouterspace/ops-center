defmodule OpsCenter.ControlPlane.Reconciler.Actuators.FuseboxMigrateGateDbTest do
  @moduledoc """
  B-445 §C9: `run_migrations?/4` against a REAL read.

  ## Why this test exists

  The pure half (`peer_proves_migrated?/3`) was thoroughly unit-tested and
  passed. The function that actually runs in production was not tested at all,
  and it was broken from the moment it shipped:

      SafeRead.read(query)              -> {:error, %Ash.Error.Forbidden{}}
      SafeRead.read(query, authorize?: false) -> {:ok, [...]}

  The actuator runs with NO actor and `ReplicaState`'s read policy is
  actor-gated, so every call was Forbidden. `run_migrations?` then fell through
  its `_ -> true` fail-safe and migrated unconditionally — across two real
  example_app deploys — while looking exactly like a gate correctly declining to
  skip. Testing the pure core proved the rule was right and told us nothing
  about whether it was ever consulted.

  So: this test drives the DB path. A gate that cannot read its own inputs must
  fail the suite, not the deploy.
  """
  use OpsCenter.DataCase, async: true

  import OpsCenter.Factory

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: Actuator
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState

  @target "cd5ebdd097cbf0e1a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e6f70819"
  @older "891360912252aabbccddeeff00112233445566778899aabbccddeeff001122"

  defp replica!(project, server, placement, version, opts) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: project.id,
        server_id: server.id,
        placement_name: placement,
        observed_version: version,
        health: Keyword.get(opts, :health, :ok),
        migrations_pending: Keyword.get(opts, :migrations_pending, 0),
        vm_name: "vm-#{placement}-#{String.slice(version, 0, 8)}"
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  setup do
    project = create!(:project, %{slug: "mm-#{System.unique_integer([:positive])}"})
    s1 = create!(:server, %{name: "srv-a-#{System.unique_integer([:positive])}"})
    s2 = create!(:server, %{name: "srv-b-#{System.unique_integer([:positive])}"})
    intent = %{desired_version: @target}
    %{project: project, s1: s1, s2: s2, intent: intent}
  end

  test "a healthy peer on target with zero pending migrations makes the gate SKIP",
       %{project: project, s1: s1, s2: s2, intent: intent} do
    # THE assertion that would have caught the shipped bug. Before the
    # `authorize?: false` fix this returned `true` (migrate) regardless of the
    # data, because the read was Forbidden and the fail-safe swallowed it.
    replica!(project, s1, "default", @target, migrations_pending: 0)
    replica!(project, s2, "ingest", @older, migrations_pending: 0)

    refute Actuator.run_migrations?(project, s2, intent, "ingest"),
           "gate must SKIP when a healthy peer is already on target with 0 pending migrations"
  end

  test "the answer varies with the data — it is not invariant",
       %{project: project, s1: s1, s2: s2, intent: intent} do
    # The shipped bug's signature was an answer that never changed. Pin that
    # the same call gives different answers for different peer states.
    replica!(project, s2, "ingest", @older, migrations_pending: 0)

    without_peer = Actuator.run_migrations?(project, s2, intent, "ingest")
    replica!(project, s1, "default", @target, migrations_pending: 0)
    with_peer = Actuator.run_migrations?(project, s2, intent, "ingest")

    assert without_peer == true, "no peer on target -> must migrate"
    assert with_peer == false, "peer on target -> must skip"
    refute without_peer == with_peer, "gate answer must depend on the data"
  end

  test "the first VM of a version migrates — no peer on target",
       %{project: project, s1: s1, intent: intent} do
    replica!(project, s1, "default", @older, [])
    assert Actuator.run_migrations?(project, s1, intent, "default") == true
  end

  describe "B-5264: a one-shot migration request" do
    test "wins over a healthy migrated peer", %{project: project, s1: s1, s2: s2, intent: intent} do
      replica!(project, s1, "default", @target, migrations_pending: 0)
      requested = Map.put(intent, :migrate_requested_at, DateTime.utc_now())

      refute Actuator.run_migrations?(project, s2, intent, "default")
      assert Actuator.run_migrations?(project, s2, requested, "default")
    end

    test "is consumed by the first start that honours it", %{project: project} do
      {:ok, intent} =
        ProjectIntent
        |> Ash.Changeset.for_create(:create, %{project_id: project.id, desired_version: @target}, authorize?: false)
        |> Ash.create()

      {:ok, intent} = ProjectIntent.request_migrations(intent, authorize?: false)
      assert %DateTime{} = intent.migrate_requested_at

      assert :consumed = Actuator.consume_migration_request(intent)

      assert Ash.get!(ProjectIntent, intent.id, authorize?: false).migrate_requested_at ==
               nil

      assert :none = Actuator.consume_migration_request(%{intent | migrate_requested_at: nil})
    end
  end
end
