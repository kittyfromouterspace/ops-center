defmodule OpsCenter.MissionControl.BoardTest do
  @moduledoc """
  B-2495 phase (a): the status strip, the ranked situations and "needs you".
  Pure (`assemble/2`) — the shape without a database.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.MissionControl.Board

  @now ~U[2026-11-07 09:00:00Z]

  defp situation(id, band, score, ownership, attrs \\ %{}) do
    Map.merge(
      %{
        id: id,
        key: "single:alerts:#{id}",
        band: band,
        score: score,
        title: "situation #{id}",
        rule: "single",
        rules: ["single"],
        projects: ["blog"],
        blast_radius: 1,
        evidence: [],
        ownership: ownership,
        ownership_evidence: %{},
        factors: [],
        first_seen_at: @now
      },
      attrs
    )
  end

  defp raw(attrs) do
    Map.merge(
      %{
        situations: [],
        dispositions: [],
        proposals: [],
        findings: [],
        open_alert_ids: [],
        expiring_acks: [],
        incidents: [],
        intents: [],
        down_alerts: []
      },
      attrs
    )
  end

  test "situations rank by SCORE regardless of ownership; P4 is a count" do
    board =
      Board.assemble(
        raw(%{
          situations: [
            situation("needs", "P2", 30, "needs_human"),
            situation("unowned", "P2", 40, "unowned"),
            situation("fly", "P3", 25, "in_flight"),
            situation("low", "P4", 5, "unowned")
          ]
        }),
        @now
      )

    assert Enum.map(board.situations.top, & &1.id) == ["unowned", "needs", "fly"]
    assert board.situations.p4_count == 1
    assert board.status.worst_band == "P2"
    assert board.status.p2 == 2
    assert board.status.in_flight == 1
  end

  test "the latest SHADOW verdict per situation is shown" do
    board =
      Board.assemble(
        raw(%{
          situations: [situation("s1", "P2", 30, "unowned")],
          # newest first, as load/2 reads them
          dispositions: [
            %{situation_id: "s1", verdict: :true_positive, note: "dns is dead", mode: :shadow},
            %{situation_id: "s1", verdict: :noise, note: "older", mode: :shadow}
          ]
        }),
        @now
      )

    assert [%{shadow_verdict: "true_positive", shadow_note: "dns is dead"}] = board.situations.top
  end

  test "needs you: approvals, LIVE refusals (not stale targets), human situations, findings, acks, incidents" do
    refused = %{
      id: "p2",
      status: :failed,
      tool_name: "recycle_vm",
      scope_key: "blog",
      risk_level: :guarded,
      diagnosis: nil,
      inserted_at: DateTime.shift(@now, hour: -1),
      outcome: "recycle_vm refused: :swap_in_flight"
    }

    stale = %{refused | id: "p3", outcome: "%Ash.Error.Query.NotFound{}"}
    old = %{refused | id: "p4", inserted_at: DateTime.shift(@now, day: -3)}
    waiting = %{refused | id: "p1", status: :awaiting_approval, outcome: nil}

    board =
      Board.assemble(
        raw(%{
          situations: [situation("s1", "P2", 30, "stalled"), situation("s2", "P3", 20, "unowned")],
          proposals: [waiting, refused, stale, old],
          findings: [
            %{
              number: "B-1",
              title: "dep handoff stalled",
              source: "ops-agent:deps:dep-handoff-stalled/blog",
              inserted_at: @now
            }
          ],
          expiring_acks: [
            %{
              id: "a1",
              service_name: "server3",
              alert_type: :falco_stale,
              acknowledged_until: DateTime.shift(@now, hour: 1),
              ack_reason: "pin"
            }
          ],
          incidents: [%{id: "i1", scope_key: "blog", opened_at: @now, severity_peak: :critical}]
        }),
        @now
      )

    ny = board.needs_you
    assert Enum.map(ny.approvals, & &1.id) == ["p1"]
    assert [%{id: "p2", failure_class: "refused"}] = ny.refused
    assert Enum.map(ny.situations, & &1.id) == ["s1"]

    assert ny.counts == %{
             approvals: 1,
             refused: 1,
             situations: 1,
             findings: 1,
             expiring_acks: 1,
             incidents: 1,
             questions: 0,
             assigned: 0
           }

    assert ny.count == 6
    assert board.status.needs_you == 6
  end

  test "findings: only LIVE ones are rows, older ones a count, and one a situation owns is not counted twice" do
    old = DateTime.shift(@now, day: -30)
    alert_id = "3e63e1b7-0000-4000-8000-000000000001"

    finding = fn number, source, at ->
      %{number: number, title: "f #{number}", source: source, inserted_at: at}
    end

    board =
      Board.assemble(
        raw(%{
          situations: [
            situation("s1", "P2", 30, "needs_human", %{
              ownership_evidence: %{"findings" => ["B-4"]}
            })
          ],
          open_alert_ids: [alert_id],
          findings: [
            # recent → live
            finding.("B-1", "ops-agent:metric:disk", DateTime.shift(@now, day: -2)),
            # old, but its alert is still open (written as a prefix) → live
            finding.("B-2", "ops-agent:alert:3e63e1b7", old),
            # old, wrapped full uuid of an open alert → live
            finding.("B-3", "ops-agent:alert:alert/#{alert_id}", old),
            # recent, but situation s1 already owns it → not counted
            finding.("B-4", "ops-agent:alert:#{alert_id}", @now),
            # old, alert resolved (not in open ids) → older
            finding.("B-5", "ops-agent:alert:52e283b8-e00d-4f17-a345-f6830aa6e37f", old),
            # old slug, no trigger → older
            finding.("B-6", "ops-agent:log_finding:duckdb-spill", old),
            # a short prefix never matches everything
            finding.("B-7", "ops-agent:alert:3e", old)
          ]
        }),
        @now
      )

    ny = board.needs_you
    assert Enum.map(ny.findings, & &1.number) == ["B-1", "B-2", "B-3"]
    assert ny.counts.findings == 3
    assert ny.findings_older == 3
    # the situation is counted once, under situations
    assert ny.counts.situations == 1
    assert ny.count == 4
  end

  test "automation: claims by phase with stalled first; proposal outcomes split stale_target from refusals" do
    claim = fn id, note, age_s ->
      %{
        id: id,
        project_slug: "blog",
        category: :dependencies,
        claimant: "coding_agent@s5",
        note: note,
        claimed_at: DateTime.shift(@now, second: -age_s)
      }
    end

    outcome = fn status, text -> %{status: status, outcome: text} end

    board =
      Board.assemble(
        raw(%{
          claims: [
            claim.("c1", "phase=in_flight job=1", 60),
            claim.("c2", "phase=queued job=2", 7 * 86_400),
            claim.("c3", "phase=awaiting_merge job=3", 60)
          ],
          proposal_outcomes: [
            outcome.(:executed, "ok"),
            outcome.(:executed, "ok"),
            outcome.(:failed, "%Ash.Error.Query.NotFound{}"),
            outcome.(:failed, "restart_host_unit refused: {:unit_not_owed, \"x\", []}"),
            outcome.(:failed, "recycle_vm refused: :swap_in_flight"),
            outcome.(:failed, "rpc down"),
            outcome.(:awaiting_approval, nil),
            outcome.(:rejected, nil)
          ],
          builds_rolling: [%{project: "blog", status: "building", source_ref: "abc", since: @now}],
          swaps_open: [
            %{project: "blog", server: "server4", placement: "default", phase: "draining"}
          ]
        }),
        @now
      )

    a = board.automation
    assert a.claims.total == 3
    assert [%{id: "c2", state: "stalled"} | _] = a.claims.rows
    assert a.claims.stalled == 1
    assert a.claims.by_phase == %{"in_flight" => 1, "queued" => 1, "awaiting_merge" => 1}

    assert a.proposals_7d == %{
             total: 8,
             executed: 2,
             awaiting: 1,
             rejected: 1,
             in_progress: 0,
             failed_refused: 1,
             failed_error: 1,
             failed_stale_target: 2
           }

    assert [%{status: "building"}] = a.builds
    assert [%{server: "server4"}] = a.swaps
  end

  test "changes: newest first, one line per kind, change-linked situations marked" do
    sig = fn at_min, entities, facts ->
      %{observed_at: DateTime.shift(@now, minute: -at_min), entities: entities, facts: facts}
    end

    board =
      Board.assemble(
        raw(%{
          situations: [
            situation("s1", "P2", 30, "unowned", %{
              rule: "change_proximity",
              rules: ["change_proximity", "single"]
            }),
            situation("s2", "P3", 20, "unowned")
          ],
          changes: [
            sig.(30, ["project:blog"], %{
              "change" => "build",
              "artifact" => "94f8e6f6d7ac",
              "source_ref" => "8e227081"
            }),
            sig.(5, ["project:blog", "server:server4"], %{
              "change" => "deploy",
              "placement" => "default",
              "previous_version" => "aaa",
              "target_version" => "bbb",
              "phase" => "ended",
              "outcome" => "succeeded"
            }),
            sig.(60, ["project:example_app"], %{
              "change" => "config",
              "action" => "update",
              "subjects" => ["TMPDIR"]
            })
          ],
          failed_builds: [
            %{project: "blog", source_ref: "dead", at: @now, error: "mix compile failed"}
          ]
        }),
        @now
      )

    c = board.changes
    assert Enum.map(c.rows, & &1.change) == ["deploy", "build", "config"]

    assert [
             %{project: "blog", server: "server4", summary: "default aaa → bbb (ended succeeded)"}
             | _
           ] = c.rows

    assert Enum.at(c.rows, 1).summary == "artifact 94f8e6f6d7ac from 8e227081"
    assert Enum.at(c.rows, 2).summary == "update TMPDIR"
    assert c.by_change == %{"deploy" => 1, "build" => 1, "config" => 1}
    assert [%{id: "s1"}] = c.linked_situations
    assert [%{error: "mix compile failed"}] = c.failed_builds
  end

  test "status: paused intents and down projects" do
    board =
      Board.assemble(
        raw(%{
          intents: [%{paused: true}, %{paused: false}],
          down_alerts: [%{service_name: "blog"}, %{service_name: "blog"}]
        }),
        @now
      )

    assert board.status.paused == 1
    assert board.status.projects_down == ["blog"]
    assert board.status.worst_band == nil
  end

  test "an empty board is a valid board" do
    board = Board.assemble(raw(%{}), @now)

    assert board.situations == %{all: [], top: [], more: 0, p4_count: 0}
    assert board.needs_you.count == 0
  end
end
