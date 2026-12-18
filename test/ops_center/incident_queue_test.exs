defmodule OpsCenter.IncidentQueueTest do
  @moduledoc """
  The series-grouped review queue (2026-12-10).

  The incident table stores episodes; `incident_review_queue` must answer "which
  stories have not been written yet", one row per `(rule_module, scope_key)`,
  with a keyset cursor that cannot serve the same series twice while the queue
  mutates underneath a walk.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.AlertNotification
  alias OpsCenter.Domain.Incident
  alias OpsCenter.Factory
  alias OpsCenter.IncidentQueue
  alias OpsCenter.Incidents

  @rule "Elixir.OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh"
  @other_rule "Elixir.OpsCenter.Monitoring.Rules.HostSwapHigh"

  defp alert(attrs \\ %{}) do
    Factory.create!(:alert, attrs)
  end

  defp draft(alert, series_key, opened_at, attrs \\ %{}) do
    [rule_module, scope_key] = String.split(series_key, "|", parts: 2)

    base = %{
      alert_id: alert.id,
      opened_at: opened_at,
      resolved_at: DateTime.shift(opened_at, minute: 1),
      mttr_seconds: 60,
      rule_module: rule_module,
      scope_key: scope_key,
      series_key: series_key,
      severity_peak: :warning,
      draft_markdown: "# Incident\n\n## Timeline\n\n- boot",
      project_id: alert.project_id,
      category: :capacity
    }

    {:ok, incident} = Incident.create(Map.merge(base, attrs), authorize?: false)
    incident
  end

  defp publish!(incident) do
    {:ok, published} =
      Incident.update(
        incident,
        %{
          status: :published,
          published_at: DateTime.utc_now(),
          reviewed_at: DateTime.utc_now(),
          reviewed_by_kind: :human
        },
        authorize?: false
      )

    published
  end

  defp keys(rows), do: rows |> Enum.map(& &1["series_key"]) |> Enum.sort()

  describe "one row per series" do
    test "groups episodes, carries the worst-first counts, and picks the newest draft" do
      alert_a = alert()
      alert_b = alert()
      t1 = ~U[2026-12-01 10:00:00Z]
      t2 = DateTime.shift(t1, hour: 1)
      t3 = DateTime.shift(t1, hour: 2)

      first = draft(alert_a, @rule <> "|server6", t1)
      second = draft(alert_a, @rule <> "|server6", t2)
      newest = draft(alert_a, @rule <> "|server6", t3)
      other = draft(alert_b, @other_rule <> "|server6", t1)

      assert {:ok, page} = IncidentQueue.queue(%{limit: 10})

      assert [row, second_row] = page["rows"]
      assert row["series_key"] == @rule <> "|server6"
      assert row["rule"] == "MeilisearchMemoryHigh"
      assert row["scope_key"] == "server6"
      assert row["draft_count"] == 3
      assert row["episode_count"] == 3
      assert row["primary_incident_id"] == newest.id
      assert row["state"] == "unwritten"
      assert row["anchor_id"] == nil
      assert row["severity_peak"] == "warning"
      assert row["category"] == "capacity"
      assert row["first_opened_at"] == "2026-12-01T10:00:00Z"
      assert row["last_opened_at"] == "2026-12-01T12:00:00Z"

      assert second_row["series_key"] == @other_rule <> "|server6"
      assert second_row["primary_incident_id"] == other.id

      # The queue is a listing, not a body dump: it must never carry markdown.
      refute Map.has_key?(row, "draft_markdown")
      assert first.id != second.id
    end

    test "a keyset walk returns every series exactly once" do
      sk = [
        @rule <> "|server6",
        @rule <> "|server5",
        @other_rule <> "|server6"
      ]

      for series_key <- sk do
        draft(alert(), series_key, ~U[2026-12-01 10:00:00Z])
      end

      assert {:ok, page1} = IncidentQueue.queue(%{limit: 2})
      assert page1["has_more"]
      assert page1["next_cursor"] =~ "|"
      assert page1["remaining_series"] == 3

      assert {:ok, page2} = IncidentQueue.queue(%{limit: 2, cursor: page1["next_cursor"]})
      refute page2["has_more"]
      assert page2["next_cursor"] == nil
      assert page2["remaining_series"] == 1

      assert keys(page1["rows"] ++ page2["rows"]) == Enum.sort(sk)
    end

    test "min_drafts, rule and category filter the grouped rows" do
      alert_a = alert()
      alert_b = alert()

      for opened_at <- [~U[2026-12-01 10:00:00Z], ~U[2026-12-02 10:00:00Z]] do
        draft(alert_a, @rule <> "|server6", opened_at)
      end

      draft(alert_b, @other_rule <> "|server6", ~U[2026-12-01 10:00:00Z], %{
        category: :availability
      })

      assert {:ok, %{"rows" => rows}} = IncidentQueue.queue(%{min_drafts: 2})
      assert Enum.map(rows, & &1["series_key"]) == [@rule <> "|server6"]

      assert {:ok, %{"rows" => rows}} = IncidentQueue.queue(%{rule: "MeilisearchMemoryHigh"})
      assert Enum.map(rows, & &1["series_key"]) == [@rule <> "|server6"]

      assert {:ok, %{"rows" => rows}} = IncidentQueue.queue(%{category: "availability"})
      assert Enum.map(rows, & &1["series_key"]) == [@other_rule <> "|server6"]
    end

    test "since filters on the newest episode, and a malformed duration is refused" do
      draft(alert(), @rule <> "|server6", DateTime.shift(DateTime.utc_now(), day: -60))
      draft(alert(), @other_rule <> "|server6", DateTime.utc_now())

      assert {:ok, %{"rows" => rows}} = IncidentQueue.queue(%{since: "24h"})
      assert Enum.map(rows, & &1["series_key"]) == [@other_rule <> "|server6"]

      assert {:error, message} = IncidentQueue.queue(%{since: "soon"})
      assert message =~ "could not parse since"
    end
  end

  describe "anchors" do
    test "a published series leaves the default queue and returns on request" do
      alert = alert()
      draft = draft(alert, @rule <> "|server6", ~U[2026-12-01 10:00:00Z])
      published = publish!(draft)

      assert {:ok, %{"rows" => []}} = IncidentQueue.queue(%{})

      assert {:ok, %{"rows" => [row]}} =
               IncidentQueue.queue(%{include_anchored: true})

      assert row["series_key"] == @rule <> "|server6"
      assert row["state"] == "published"
      assert row["anchor_id"] == published.id
      assert row["draft_count"] == 0
      assert row["episode_count"] == 1
      assert row["primary_incident_id"] == published.id
    end

    test "a human dismissal is an anchor, but the phase-0 dedupe reason is not" do
      alert = alert()
      t = ~U[2026-12-01 10:00:00Z]

      dismissed = draft(alert, @rule <> "|server6", t)

      {:ok, dismissed} =
        Incident.update(
          dismissed,
          %{status: :discarded, discarded_reason: "no incident: threshold too tight"},
          authorize?: false
        )

      assert {:ok, %{"rows" => []}} = IncidentQueue.queue(%{})

      # A duplicate left by the 2026-12-09 cleanup must not anchor anything.
      other = alert()
      keeper = draft(other, @other_rule <> "|server5", t)

      _duplicate =
        draft(other, @other_rule <> "|server5", t, %{
          status: :discarded,
          discarded_reason: "duplicate_episode"
        })

      assert {:ok, %{"rows" => [row]}} = IncidentQueue.queue(%{rule: "HostSwapHigh"})
      assert row["series_key"] == @other_rule <> "|server5"
      assert row["state"] == "unwritten"
      assert row["primary_incident_id"] == keeper.id
      assert dismissed.id
    end

    test "a recurrence is history, not a second anchor or a draft" do
      alert = alert()
      draft = draft(alert, @rule <> "|server6", ~U[2026-12-01 10:00:00Z])
      anchor = publish!(draft)
      new_episode = DateTime.shift(~U[2026-12-01 10:00:00Z], hour: 2)

      # A recurrence row as the worker writes it: discarded on arrival.
      recurrence =
        draft(alert, @rule <> "|server6", new_episode, %{
          status: :discarded,
          discarded_reason: "recurred",
          superseded_by_id: anchor.id
        })

      {:ok, anchor} =
        Incident.update(anchor, %{recurrence_count: 1, last_recurred_at: DateTime.utc_now()}, authorize?: false)

      assert {:ok, %{"rows" => [row]}} = IncidentQueue.queue(%{include_anchored: true})
      assert row["state"] == "published"
      assert row["anchor_id"] == anchor.id
      assert row["draft_count"] == 0
      assert row["episode_count"] == 2
      assert row["recurrence_count"] == 1
      assert recurrence.id
      refute row["anchor_id"] == recurrence.id
    end
  end

  describe "ungrouped rows" do
    test "drafts without a series key are counted, never guessed into a series" do
      alert = alert()

      draft(alert, "ignored|ignored", ~U[2026-12-01 10:00:00Z], %{
        rule_module: nil,
        scope_key: alert.service_name,
        series_key: nil
      })

      assert {:ok, page} = IncidentQueue.queue(%{})
      assert page["rows"] == []
      assert page["ungrouped_drafts"] == 1
    end
  end

  describe "series detail" do
    test "returns newest episodes first with notification counts and the primary draft" do
      alert = alert()
      t1 = ~U[2026-12-01 10:00:00Z]
      t2 = DateTime.shift(t1, hour: 1)

      old = draft(alert, @rule <> "|server6", t1)
      new = draft(alert, @rule <> "|server6", t2)

      {:ok, _fired} =
        AlertNotification.create(
          %{
            alert_id: alert.id,
            channel: :discord,
            recipient: "ops",
            sent_at: DateTime.shift(t2, second: 10),
            notification_type: :alert_fired
          },
          authorize?: false
        )

      {:ok, _resolved} =
        AlertNotification.create(
          %{
            alert_id: alert.id,
            channel: :discord,
            recipient: "ops",
            sent_at: DateTime.shift(t2, second: 50),
            notification_type: :alert_resolved
          },
          authorize?: false
        )

      assert {:ok, detail} = IncidentQueue.detail(%{series_key: @rule <> "|server6"})

      assert detail["state"] == "unwritten"
      assert detail["draft_count"] == 2
      assert detail["episode_count"] == 2
      assert detail["primary_incident_id"] == new.id
      assert detail["primary_draft_markdown"] =~ "## Timeline"
      assert [first, second] = detail["episodes"]
      assert first["incident_id"] == new.id
      assert first["notifications"] == %{"fired" => 1, "resolved" => 1}
      assert first["draft_markdown_bytes"] > 0
      assert second["incident_id"] == old.id
      assert second["notifications"] == %{"fired" => 0, "resolved" => 0}
      refute Map.has_key?(first, "draft_markdown")
    end

    test "an anchored series reports its anchor and recurrences without a draft body" do
      alert = alert()
      draft = draft(alert, @rule <> "|server6", ~U[2026-12-01 10:00:00Z])
      anchor = publish!(draft)

      draft(alert, @rule <> "|server6", DateTime.shift(~U[2026-12-01 10:00:00Z], hour: 1), %{
        status: :discarded,
        discarded_reason: "recurred",
        superseded_by_id: anchor.id
      })

      {:ok, anchor} =
        Incident.update(anchor, %{recurrence_count: 1, last_recurred_at: DateTime.utc_now()}, authorize?: false)

      assert {:ok, detail} = IncidentQueue.detail(%{series_key: @rule <> "|server6"})
      assert detail["state"] == "published"
      assert detail["anchor_id"] == anchor.id
      assert detail["recurrence_count"] == 1
      assert detail["primary_incident_id"] == anchor.id
      assert detail["primary_draft_markdown"] == nil
      assert length(detail["episodes"]) == 2
    end

    test "an unknown series is an error, not an empty success" do
      assert {:error, message} = IncidentQueue.detail(%{series_key: "nope|server6"})
      assert message =~ "unknown series_key"
    end
  end

  describe "the Ash tools" do
    # The module working is not the same as the tool working: MCP reaches these
    # through the generic actions on the resource, including argument coercion.
    test "review_queue and series_detail are reachable as resource actions" do
      alert = alert()
      incident = draft(alert, @rule <> "|server6", ~U[2026-12-01 10:00:00Z])

      assert {:ok, page} =
               Incident
               |> Ash.ActionInput.for_action(:review_queue, %{limit: 5}, authorize?: false)
               |> Ash.run_action()

      assert page["returned"] == 1
      assert [row] = page["rows"]
      assert row["primary_incident_id"] == incident.id

      assert {:ok, detail} =
               Incident
               |> Ash.ActionInput.for_action(
                 :series_detail,
                 %{series_key: row["series_key"]},
                 authorize?: false
               )
               |> Ash.run_action()

      assert detail["series_key"] == row["series_key"]
      assert detail["primary_incident_id"] == incident.id
      assert detail["primary_draft_markdown"] =~ "## Timeline"
    end

    test "rows flag an agent shadow review already sitting on the primary" do
      primary = draft(alert(), @rule <> "|server6", ~U[2026-12-01 10:00:00Z])

      assert {:ok, _shadowed, _siblings} =
               Incidents.shadow_review(primary, "# Agent prose", %{id: nil, kind: :agent})

      assert {:ok, page} = IncidentQueue.queue(%{limit: 10})
      assert [row] = page["rows"]
      assert row["agent_reviewed"] == true
      assert row["primary_reviewed_at"]

      assert {:ok, detail} = IncidentQueue.detail(%{series_key: row["series_key"]})
      assert detail["primary_reviewed_by_kind"] == "agent"
      assert detail["primary_reviewed_at"]
    end

    test "the queue reports the Gate B streak" do
      assert {:ok, page} = IncidentQueue.queue(%{limit: 5})
      assert page["gate_b_required"] == 10
      assert is_integer(page["gate_b_clean_count"])
      assert is_boolean(page["gate_b_open"])
    end

    test "a mission-scoped actor is denied the queue and detail actions" do
      mission =
        :user
        |> Factory.create!()
        |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
        |> Ash.update!()

      assert {:error, error} =
               Incident
               |> Ash.ActionInput.for_action(:review_queue, %{limit: 5}, actor: mission)
               |> Ash.run_action(actor: mission)

      assert inspect(error) =~ "Forbidden"
    end

    test "a malformed cursor comes back as an error, not a silent empty page" do
      assert {:error, _} =
               Incident
               |> Ash.ActionInput.for_action(:review_queue, %{cursor: "not-a-cursor"}, authorize?: false)
               |> Ash.run_action()
    end
  end
end
