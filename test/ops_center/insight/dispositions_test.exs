defmodule OpsCenter.Insight.DispositionsTest do
  @moduledoc """
  B-2482: `record_disposition` — the evidence decides. A verdict is accepted
  only if every citation is a signal in the situation's members or
  recent_changes and the root entity is in its entities or neighbourhood.
  Shadow verdicts never move a situation's status.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Insight.CorrelateJob
  alias OpsCenter.Insight.Dispositions
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Queries
  alias OpsCenter.Insight.Signals
  alias OpsCenter.Insight.Situation
  alias OpsCenter.Insight.SituationDisposition

  defp advisory_alert(scope, slug) do
    Alert.upsert_for_service!(
      %{
        service_name: scope,
        alert_type: :dep_vulnerable,
        severity: :warning,
        status: :active,
        message: "#{scope} has GHSA-M",
        metadata: %{"ghsa_id" => "GHSA-M", "project_slug" => slug}
      },
      authorize?: false
    )
  end

  setup do
    graph = EntityGraph.build([{"blog", "server4"}])
    advisory_alert("blog/bandit@1.13.1", "blog")
    advisory_alert("ops_center/bandit@1.13.1", "ops_center")
    {:ok, _} = CorrelateJob.run(graph: graph)

    Signals.emit(%{
      kind: :change,
      source_ref: "test:deploy",
      entities: ["project:blog"],
      facts: %{"what" => "deploy"}
    })

    situation = Situation.by_key!("same_advisory:advisory:GHSA-M", authorize?: false)
    {:ok, bundle} = Queries.get_situation(situation.id, graph: graph)

    %{situation: situation, bundle: bundle, graph: graph}
  end

  defp args(situation, bundle, overrides \\ %{}) do
    Map.merge(
      %{
        situation_id: situation.id,
        verdict: :noise,
        root_entity: "advisory:GHSA-M",
        cited_signal_ids: [hd(bundle.members).id]
      },
      overrides
    )
  end

  test "a shadow verdict is recorded and shown, but the status does not move", %{
    situation: s,
    bundle: b,
    graph: g
  } do
    assert {:ok, %{mode: :shadow, status: :open, shadow_disposition: "noise", disposition: nil}} =
             Dispositions.record(args(s, b), %{email: "sage@agent"}, graph: g)

    assert [%{verdict: :noise, mode: :shadow, recorded_by: "sage@agent"}] =
             SituationDisposition.for_situation!(s.id, authorize?: false)

    assert Ash.get!(Situation, s.id, authorize?: false).status == :open
  end

  @admin %{platform_role: :admin, email: "operator@test"}

  test "a live verdict sets the disposition and moves the status", %{
    situation: s,
    bundle: b,
    graph: g
  } do
    assert {:ok, %{status: :dismissed, disposition: "noise"}} =
             Dispositions.record(args(s, b, %{mode: :live}), @admin, graph: g)

    assert {:ok, %{status: :investigating, disposition: "true_positive"}} =
             Dispositions.record(args(s, b, %{mode: :live, verdict: :true_positive}), @admin, graph: g)

    # History is append-only, newest first; get_situation returns it.
    {:ok, bundle} = Queries.get_situation(s.id, graph: g)
    assert Enum.map(bundle.dispositions, & &1.verdict) == [:true_positive, :noise]
  end

  # B-2752: sage has P3 authority — the SAME word means different things from
  # the two actors. Sage's `known` ("real, already owned — coder run in
  # flight / finding filed") keeps the situation on the board; the owner's
  # `known` (Mission Control one-click, B-2620 UX) dismisses it.
  test "a live `known` verdict: the agent keeps the situation, the owner dismisses it", %{
    situation: s,
    bundle: b,
    graph: g
  } do
    agent = %{platform_role: :user, email: "sage@agent"}

    # The sage identity is allowlisted for live verdicts (config); pin the
    # test's actor onto it. A random user key stays refused (test below).
    Application.put_env(:ops_center, :sage_disposition_actors, ["sage@agent"])
    on_exit(fn -> Application.delete_env(:ops_center, :sage_disposition_actors) end)

    assert {:ok, %{status: :open, disposition: "known"}} =
             Dispositions.record(args(s, b, %{mode: :live, verdict: :known}), agent, graph: g)

    # The owner's one-click `known` still dismisses (B-2620 UX unchanged).
    assert {:ok, %{status: :dismissed, disposition: "known"}} =
             Dispositions.record(args(s, b, %{mode: :live, verdict: :known}), @admin, graph: g)

    {:ok, bundle} = Queries.get_situation(s.id, graph: g)
    assert Enum.map(bundle.dispositions, & &1.verdict) == [:known, :known]
  end

  test "a live verdict from a non-admin actor is refused, and nothing is written", %{
    situation: s,
    bundle: b,
    graph: g
  } do
    agent = %{platform_role: :user, email: "sage@agent"}

    assert {:error, %{field: :mode}} =
             Dispositions.record(args(s, b, %{mode: :live}), agent, graph: g)

    assert {:error, %{field: :mode}} =
             Dispositions.record(args(s, b, %{mode: :live}), nil, graph: g)

    assert SituationDisposition.for_situation!(s.id, authorize?: false) == []
    assert Ash.get!(Situation, s.id, authorize?: false).status == :open
  end

  test "a failed situation update rolls the verdict row back", %{
    situation: s,
    bundle: b,
    graph: g
  } do
    fail = fn _situation, _verdict, _mode, _actor -> {:error, :boom} end

    assert {:error, :boom} =
             Dispositions.record(args(s, b), %{email: "sage@agent"},
               graph: g,
               apply_verdict: fail
             )

    assert SituationDisposition.for_situation!(s.id, authorize?: false) == []
  end

  test "a recent change is citable too", %{situation: s, bundle: b, graph: g} do
    [change] = b.recent_changes

    assert {:ok, _} =
             Dispositions.record(
               args(s, b, %{verdict: :benign_change, cited_signal_ids: [change.id]}),
               nil,
               graph: g
             )
  end

  test "a citation outside the situation's evidence is rejected, and nothing is written", %{
    situation: s,
    bundle: b,
    graph: g
  } do
    stranger = Ecto.UUID.generate()

    assert {:error, %{field: :cited_signal_ids, message: message}} =
             Dispositions.record(
               args(s, b, %{cited_signal_ids: [hd(b.members).id, stranger]}),
               nil,
               graph: g
             )

    assert message =~ stranger
    assert SituationDisposition.for_situation!(s.id, authorize?: false) == []
  end

  test "no citation is rejected", %{situation: s, bundle: b, graph: g} do
    assert {:error, %{field: :cited_signal_ids}} =
             Dispositions.record(args(s, b, %{cited_signal_ids: []}), nil, graph: g)
  end

  test "a root entity outside the situation and its neighbourhood is rejected", %{
    situation: s,
    bundle: b,
    graph: g
  } do
    assert {:error, %{field: :root_entity}} =
             Dispositions.record(args(s, b, %{root_entity: "server:server9"}), nil, graph: g)

    # A graph neighbour is fine: blog runs on server4.
    assert "project:blog" in b.neighbourhood

    assert {:ok, _} =
             Dispositions.record(args(s, b, %{root_entity: "project:blog"}), nil, graph: g)
  end

  test "an unknown situation is rejected", %{situation: s, bundle: b, graph: g} do
    assert {:error, %{field: :situation_id}} =
             Dispositions.record(args(s, b, %{situation_id: Ecto.UUID.generate()}), nil, graph: g)
  end

  test "the MCP action runs through Ash for a non-admin agent key", %{situation: s, bundle: b} do
    agent = %{platform_role: :user, id: Ecto.UUID.generate(), email: "sage@agent"}

    assert {:ok, %{mode: :shadow}} =
             SituationDisposition.record_disposition(
               s.id,
               :noise,
               "advisory:GHSA-M",
               [hd(b.members).id],
               actor: agent
             )
  end
end
