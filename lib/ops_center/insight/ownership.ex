defmodule OpsCenter.Insight.Ownership do
  @moduledoc """
  B-2493: who, if anyone, is on a situation — derived in code each correlation
  run from what the fleet already records, never typed in by hand.

  A ranked queue that cannot tell "handled" from "nobody is on it" puts work in
  progress at the top: on 2026-11-04 the four Ash CVE situations ranked first
  while coding_agent already held claims on every one of them.

  ## States (first match wins)

    * `stalled` — someone took it and it is not moving: a claim whose phase is
      `stalled`, a claim still `queued` 24 h after it was taken, or a
      proposal for a member REFUSED at dispatch in the last 24 h
      (`ProposalOutcome :refused`, e.g. the 11-04 `no_rung`). Flagged, not
      discounted.
    * `needs_human` — an open ops-agent finding names a member
      (`ops-agent:alert:<id prefix>`, `ops-agent:deps:dep-needs-human/<project>`
      or `…/dep-handoff-stalled/<project>` on a dependencies member), or a
      member's proposal is awaiting approval. Flagged, not discounted.
    * `in_flight` — EVERY member is covered by a live alert claim on its
      {project, category} with phase `queued` / `in_flight` / `awaiting_merge`
      (or no phase: the pre-B-2492 claim format), or by an approved / executing
      proposal. Discounted ×0.6 by the scorer.
    * `partial` — some members are covered that way, some are not. Not
      discounted; `evidence["uncovered"]` lists the uncovered member refs.
    * `acked` — every member is an acknowledged alert, with a reason and an
      unexpired ack.
    * `unowned` — none of the above.

  `evidence` names what decided it: claim ids (with phase and job), proposal ids
  (with status / failure class) and finding numbers.
  """

  alias OpsCenter.Agent.ProposalOutcome

  @stale_after_s 24 * 3600
  @moving_phases ~w(queued in_flight awaiting_merge)

  @type ctx :: %{claims: [map()], proposals: [map()], findings: [map()]}

  @doc "Ownership of a situation from its member observations (pure)."
  @spec derive([map()], ctx(), DateTime.t()) :: %{state: String.t(), evidence: map()}
  def derive(members, ctx, now) do
    claims = Enum.filter(ctx.claims, &claim_matches?(&1, members))
    proposals = Enum.filter(ctx.proposals, &proposal_matches?(&1, members))
    findings = Enum.filter(ctx.findings, &finding_matches?(&1, members))

    claim_states = Enum.map(claims, &{&1, claim_state(&1, now)})

    proposal_states =
      proposals
      |> Enum.map(&{&1, proposal_state(&1, now)})
      |> Enum.reject(fn {_, s} -> is_nil(s) end)

    states =
      Enum.map(claim_states, &elem(&1, 1)) ++
        Enum.map(proposal_states, &elem(&1, 1)) ++ Enum.map(findings, fn _ -> "needs_human" end)

    # B-3224: a recorded deferral is explicit, not an ack that silently ages.
    deferred? =
      members != [] and Enum.all?(members, &(get_in(&1, [:metadata, "deferred"]) == true))

    # #299 review: a discount is earned only when EVERY member is being worked
    # on. One claim on one of three projects sharing an advisory leaves two
    # projects exposed: that is `partial` — no discount, uncovered refs listed.
    moving = fn m ->
      Enum.any?(claim_states, fn {c, s} -> s == "in_flight" and claim_matches?(c, [m]) end) or
        Enum.any?(proposal_states, fn {p, s} -> s == "in_flight" and proposal_matches?(p, [m]) end)
    end

    uncovered = members |> Enum.reject(moving) |> Enum.map(& &1.ref) |> Enum.sort()

    state =
      cond do
        "stalled" in states -> "stalled"
        deferred? -> "deferred"
        "needs_human" in states -> "needs_human"
        "in_flight" in states and uncovered == [] -> "in_flight"
        "in_flight" in states -> "partial"
        members != [] and Enum.all?(members, &acked?(&1, now)) -> "acked"
        true -> "unowned"
      end

    %{
      state: state,
      evidence: %{
        "claims" =>
          Enum.map(claim_states, fn {c, s} ->
            %{
              "id" => to_string(c.id),
              "phase" => phase(c),
              "job" => job(c),
              "claimant" => c[:claimant],
              "state" => s
            }
          end),
        "proposals" =>
          Enum.map(proposal_states, fn {p, s} ->
            %{
              "id" => to_string(p.id),
              "status" => to_string(p.status),
              "failure_class" => failure_class(p),
              "state" => s
            }
          end),
        "findings" => Enum.map(findings, & &1.number),
        "uncovered" => if(state == "partial", do: uncovered, else: [])
      }
    }
  end

  @doc "`phase=queued job=35981 — …` → `\"queued\"`; nil for the old claim format."
  @spec phase(map()) :: String.t() | nil
  def phase(claim), do: note_field(claim, "phase")

  defp job(claim), do: note_field(claim, "job")

  defp note_field(claim, key) do
    case Regex.run(~r/\b#{key}=(\S+)/, claim[:note] || "") do
      [_, v] -> v
      _ -> nil
    end
  end

  @doc ~s{A claim's state: `"stalled"` (phase stalled, or queued too long) or `"in_flight"` (pure).}
  @spec claim_state(map(), DateTime.t()) :: String.t()
  def claim_state(claim, now) do
    age = claim[:claimed_at] && DateTime.diff(now, claim.claimed_at, :second)

    case phase(claim) do
      "stalled" -> "stalled"
      "queued" when is_integer(age) and age > @stale_after_s -> "stalled"
      p when p in @moving_phases or is_nil(p) -> "in_flight"
      _other -> "in_flight"
    end
  end

  defp proposal_state(%{status: status} = p, now) do
    recent? =
      match?(%DateTime{}, p[:inserted_at]) and
        DateTime.diff(now, p.inserted_at, :second) <= @stale_after_s

    case to_string(status) do
      "awaiting_approval" -> "needs_human"
      s when s in ["approved", "executing"] -> "in_flight"
      "failed" -> if recent? and failure_class(p) == "refused", do: "stalled"
      _ -> nil
    end
  end

  defp failure_class(%{status: status, outcome: outcome}) do
    if to_string(status) == "failed",
      do: outcome |> ProposalOutcome.classify() |> then(&(&1 && to_string(&1)))
  end

  defp failure_class(_), do: nil

  defp claim_matches?(claim, members) do
    Enum.any?(
      members,
      &(claim.project_slug in &1.projects and to_string(claim.category) == &1.category)
    )
  end

  defp proposal_matches?(p, members) do
    Enum.any?(members, fn m ->
      case {to_string(p.trigger_type), m.id} do
        {"alert", id} -> p.trigger_id == id
        {"log_finding", "lf-" <> id} -> p.trigger_id == id
        _ -> false
      end
    end)
  end

  defp finding_matches?(%{source: "ops-agent:alert:" <> prefix}, members),
    do: prefix != "" and Enum.any?(members, &String.starts_with?(&1.id, prefix))

  defp finding_matches?(%{source: "ops-agent:deps:" <> rest}, members) do
    case String.split(rest, "/", parts: 3) do
      [kind, project | _] when kind in ["dep-needs-human", "dep-handoff-stalled"] ->
        Enum.any?(members, &(project in &1.projects and &1.category == "dependencies"))

      _ ->
        false
    end
  end

  defp finding_matches?(_, _), do: false

  defp acked?(m, now) do
    m[:status] == "acknowledged" and is_binary(m[:ack_reason]) and m[:ack_reason] != "" and
      match?(%DateTime{}, m[:acknowledged_until]) and DateTime.after?(m.acknowledged_until, now)
  end
end
