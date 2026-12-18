defmodule OpsCenter.Domain.ReconcilerDecisionTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Factory

  require Ash.Query

  # B-472: the `:drain_when_idle` reap gate (reconciler.ex) emits the decision
  # `:swap_wait_idle`. If that atom is not in the `ReconcilerDecision.decision`
  # `one_of`, `record` fails validation every tick — the persist is fail-soft so
  # it never wedged actuation, but a drain deploy produced ZERO decision rows
  # (blind audit trail) and spammed a warning per tick. Guard the atom.
  test "record accepts the :swap_wait_idle drain-gate decision" do
    project = Factory.create!(:project)
    server = Factory.create!(:server)

    assert {:ok, decision} =
             ReconcilerDecision
             |> Ash.Changeset.for_create(
               :record,
               %{
                 project_id: project.id,
                 server_id: server.id,
                 decision: :swap_wait_idle,
                 reason: "awaiting drain_safe from outgoing VM",
                 shadow: true
               },
               authorize?: false
             )
             |> Ash.create()

    assert decision.decision == :swap_wait_idle
  end

  # B-472 (fail-soft): a decision atom not in the `one_of` — e.g. a future
  # reconciler decision shipped before the enum is widened — must degrade to a
  # handled `{:error, %Ash.Error.Invalid{}}`, NOT a raise. Both persist paths
  # (Loop.persist/5, ShadowRun.persist/3) `case` on this result and additionally
  # wrap it in try/rescue, so the decision table can never wedge actuation. This
  # test pins the "handled error, not a crash" half of the contract.
  test "record rejects an unknown decision atom as a handled error (never raises)" do
    project = Factory.create!(:project)
    server = Factory.create!(:server)

    assert {:error, %Ash.Error.Invalid{}} =
             ReconcilerDecision
             |> Ash.Changeset.for_create(
               :record,
               %{
                 project_id: project.id,
                 server_id: server.id,
                 decision: :some_future_decision_atom,
                 reason: "an atom a newer reconciler emits before the enum is widened",
                 shadow: true
               },
               authorize?: false
             )
             |> Ash.create()
  end
end
