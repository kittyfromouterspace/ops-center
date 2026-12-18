defmodule OpsCenter.Insight.OwnershipTest do
  @moduledoc """
  B-2493: who is on a situation, derived from claims, proposals, ops-agent
  findings and acks. On 2026-11-04 the four Ash CVE situations ranked first
  while coding_agent already held claims on all of them.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Agent.ProposalOutcome
  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Ownership
  alias OpsCenter.Insight.Scorer

  @now ~U[2026-11-04 20:00:00Z]
  @empty %{claims: [], proposals: [], findings: []}

  defp alert(id, attrs \\ %{}) do
    Correlator.observation(
      Map.merge(
        %{
          id: id,
          alert_type: "dep_vulnerable",
          severity: "warning",
          category: "dependencies",
          message: id,
          owner_slug: "blog",
          metadata: %{},
          status: "active"
        },
        attrs
      )
    )
  end

  defp claim(attrs),
    do:
      Map.merge(
        %{
          id: "c1",
          project_slug: "blog",
          category: :dependencies,
          claimant: "coding_agent@fleet",
          claimed_at: DateTime.shift(@now, minute: -10)
        },
        attrs
      )

  describe "ProposalOutcome.classify/1 — the real failure texts from prod" do
    test "the target was gone or no longer owed: stale_target" do
      assert ProposalOutcome.classify(
               "%Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{primary_key: nil, resource: OpsCenter.Domain.Alert}]}"
             ) == :stale_target

      assert ProposalOutcome.classify(
               ~s|%Ash.Error.Invalid{errors: [%Ash.Error.Query.InvalidArgument{field: :id, message: "is invalid"}]}|
             ) == :stale_target

      assert ProposalOutcome.classify(
               ~s|restart_host_unit refused: {:dispatch_refused, {:no_rung, "restart_units", "converged"}}|
             ) == :stale_target

      assert ProposalOutcome.classify(
               ~s|restart_host_unit refused: {:dispatch_refused, {:unit_not_owed, "fusebox.service", ["patroni.service"]}}|
             ) == :stale_target
    end

    test "B-2498: any no_rung means the host owes nothing at that rung any more: stale_target" do
      assert ProposalOutcome.classify(
               ~s|restart_host_unit refused: {:dispatch_refused, {:no_rung, "restart_units", "apply_updates"}}|
             ) == :stale_target
    end

    test "a guard said no to a live target: refused" do
      assert ProposalOutcome.classify("recycle_vm refused: :swap_in_flight") == :refused
    end

    test "anything else: error" do
      assert ProposalOutcome.classify(~s|{:simulate_failed, "server3", {:error, "Fusebox RPC failed: :nodedown"}}|) ==
               :error

      assert ProposalOutcome.classify(nil) == nil
    end
  end

  describe "derive/3" do
    test "a live claim on the member's {project, category} is in_flight, with phase and job as evidence" do
      c = claim(%{note: "phase=awaiting_merge job=35660 — DepFixes: branch pushed"})
      owned = Ownership.derive([alert("a1")], %{@empty | claims: [c]}, @now)

      assert owned.state == "in_flight"

      assert [%{"id" => "c1", "phase" => "awaiting_merge", "job" => "35660"}] =
               owned.evidence["claims"]
    end

    test "a same_advisory across 3 projects with ONE claim is partial at full score, the rest listed uncovered" do
      members =
        for p <- ~w(blog ops_center app_c),
            do: alert("a-#{p}", %{owner_slug: p, metadata: %{"ghsa_id" => "GHSA-X"}})

      c = claim(%{note: "phase=queued job=1"})

      owned = Ownership.derive(members, %{@empty | claims: [c]}, @now)
      assert owned.state == "partial"
      assert owned.evidence["uncovered"] == ["alerts:a-app_c", "alerts:a-ops_center"]

      [s] = Correlator.correlate(members, EntityGraph.empty())
      full = Scorer.score(Map.put(s, :ownership, "unowned"), members, @now)
      part = Scorer.score(Map.put(s, :ownership, owned.state), members, @now)
      assert part.score == full.score

      # Every project claimed → in_flight, discounted.
      claims =
        for {p, i} <- Enum.with_index(~w(blog ops_center app_c)),
            do: claim(%{id: "c#{i}", project_slug: p, note: "phase=queued"})

      assert %{state: "in_flight", evidence: %{"uncovered" => []}} =
               Ownership.derive(members, %{@empty | claims: claims}, @now)
    end

    test "a claim on another category or project does not own it" do
      ctx = %{
        @empty
        | claims: [claim(%{category: :availability}), claim(%{id: "c2", project_slug: "app_c"})]
      }

      assert Ownership.derive([alert("a1")], ctx, @now).state == "unowned"
    end

    test "a claim still queued after 24h, or with phase stalled, is stalled" do
      old = claim(%{note: "phase=queued job=1", claimed_at: DateTime.shift(@now, hour: -25)})
      assert Ownership.derive([alert("a1")], %{@empty | claims: [old]}, @now).state == "stalled"

      assert Ownership.derive(
               [alert("a1")],
               %{@empty | claims: [claim(%{note: "phase=stalled"})]},
               @now
             ).state == "stalled"
    end

    test "a proposal refused at dispatch in the last 24h stalls it; a stale-target failure does not" do
      refused = %{
        id: "p1",
        trigger_type: "alert",
        trigger_id: "a1",
        status: :failed,
        inserted_at: DateTime.shift(@now, hour: -1),
        outcome: "recycle_vm refused: :swap_in_flight"
      }

      stale = %{refused | id: "p2", outcome: "%Ash.Error.Query.NotFound{}"}

      assert %{state: "stalled", evidence: %{"proposals" => [%{"failure_class" => "refused"}]}} =
               Ownership.derive([alert("a1")], %{@empty | proposals: [refused]}, @now)

      assert Ownership.derive([alert("a1")], %{@empty | proposals: [stale]}, @now).state ==
               "unowned"
    end

    test "a proposal awaiting approval, or an open ops-agent finding, needs a human" do
      waiting = %{
        id: "p1",
        trigger_type: "alert",
        trigger_id: "a1",
        status: :awaiting_approval,
        inserted_at: @now
      }

      assert Ownership.derive([alert("a1")], %{@empty | proposals: [waiting]}, @now).state ==
               "needs_human"

      by_alert = %{number: "B-2490", source: "ops-agent:alert:964e9c4b"}

      assert Ownership.derive(
               [alert("964e9c4b-0000-0000-0000-000000000000")],
               %{@empty | findings: [by_alert]},
               @now
             ).state == "needs_human"

      by_project = %{number: "B-2476", source: "ops-agent:deps:dep-needs-human/blog"}

      assert %{state: "needs_human", evidence: %{"findings" => ["B-2476"]}} =
               Ownership.derive([alert("a1")], %{@empty | findings: [by_project]}, @now)
    end

    test "B-3224: a recorded deferral is its own ownership state" do
      members = [alert("a", %{metadata: %{"deferred" => true}})]

      assert %{state: "deferred"} = Ownership.derive(members, @empty, @now)
    end

    test "precedence: stalled beats needs_human beats in_flight" do
      ctx = %{
        claims: [claim(%{note: "phase=in_flight"})],
        proposals: [
          %{
            id: "p1",
            trigger_type: "alert",
            trigger_id: "a1",
            status: :awaiting_approval,
            inserted_at: @now
          }
        ],
        findings: []
      }

      assert Ownership.derive([alert("a1")], ctx, @now).state == "needs_human"
      ctx = %{ctx | claims: [claim(%{note: "phase=stalled"})]}
      assert Ownership.derive([alert("a1")], ctx, @now).state == "stalled"
    end

    test "acked only when EVERY member is acked with a reason and an unexpired ack" do
      acked = fn id, until ->
        alert(id, %{
          status: "acknowledged",
          ack_reason: "falco pin pending",
          acknowledged_until: until
        })
      end

      future = DateTime.shift(@now, hour: 1)

      assert Ownership.derive([acked.("a1", future), acked.("a2", future)], @empty, @now).state ==
               "acked"

      assert Ownership.derive([acked.("a1", future), alert("a2")], @empty, @now).state ==
               "unowned"

      assert Ownership.derive([acked.("a1", DateTime.shift(@now, minute: -1))], @empty, @now).state ==
               "unowned"
    end
  end

  describe "scorer v4 discounts" do
    defp scored(obs, ownership, opts \\ []) do
      [s] = Correlator.correlate([obs], EntityGraph.empty())
      Map.merge(s, Scorer.score(Map.put(s, :ownership, ownership), [obs], @now, opts))
    end

    defp tenancy,
      do:
        alert("ash", %{
          message: "blog: ash has active advisory EEF-CVE-2026-96581: one tenant can take over another tenant's records",
          metadata: %{"ghsa_id" => "EEF-CVE-2026-96581"}
        })

    test "in_flight × 0.6 and acked × 0.3, recorded as the ownership factor" do
      unowned = scored(tenancy(), "unowned")
      in_flight = scored(tenancy(), "in_flight")
      acked = scored(tenancy(), "acked")

      assert in_flight.score < unowned.score
      assert acked.score < in_flight.score
      assert acked.band == "P4"

      assert %{"state" => "in_flight", "multiplier" => 0.6} =
               Enum.find(in_flight.factors, &(&1["name"] == "ownership"))
    end

    test "stalled and needs_human are flagged, not discounted" do
      assert scored(tenancy(), "stalled").score == scored(tenancy(), "unowned").score
      assert scored(tenancy(), "needs_human").score == scored(tenancy(), "unowned").score
    end

    test "a critical outage stays P1 whatever its ownership" do
      down =
        alert("down", %{
          alert_type: "http_down",
          severity: "critical",
          category: "availability",
          message: "blog is down"
        })

      assert scored(down, "acked").band == "P1"
      assert scored(down, "in_flight").band == "P1"
    end

    test "a critical, user-facing project ranks above a low-importance internal one" do
      projects = %{"blog" => %{importance: :critical, user_facing: true}}
      low = %{"blog" => %{importance: :low, user_facing: false}}

      assert scored(tenancy(), "unowned", projects: projects).score >
               scored(tenancy(), "unowned", projects: low).score
    end
  end
end
