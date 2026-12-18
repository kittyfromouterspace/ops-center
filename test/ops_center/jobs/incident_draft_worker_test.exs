defmodule OpsCenter.Jobs.IncidentDraftWorkerTest do
  @moduledoc """
  Episode dedupe (2026-12-09) and series recurrence collapse (2026-12-10).

  The worker used to insert unconditionally on every resolve. Because an alert
  can resolve many times inside one episode (flaps, re-resolves, reconciler
  retries), that produced 1,064 live drafts for 208 alerts — one episode
  carried 117 copies. These tests pin the three layers of the fix:

    * the worker treats a second resolve of the same episode as a no-op,
    * the partial unique index makes that invariant hold even if two resolves
      race the worker's read,
    * once a series has an anchor (a write-up or a human dismissal), a new
      episode is recorded as a recurrence — never a draft — and the anchor's
      counters/timeline move.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Incident
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.IncidentDraftWorker
  alias OpsCenter.Repo

  require Ash.Query

  @opened_at ~U[2026-12-01 10:00:00Z]
  @resolved_at ~U[2026-12-01 10:20:00Z]
  @rule "Elixir.OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh"

  defp create_alert(attrs \\ []) do
    Factory.create!(
      :alert,
      Keyword.merge(
        [
          service_name: "server6",
          metadata: %{"rule_module" => @rule},
          first_failed_at: @opened_at,
          resolved_at: @resolved_at
        ],
        attrs
      )
    )
  end

  defp perform(alert) do
    IncidentDraftWorker.perform(%{args: %{"alert_id" => alert.id}})
  end

  defp drafts_for(alert_id) do
    Incident
    |> Ash.Query.filter(alert_id == ^alert_id and status == :draft)
    |> Ash.read!(authorize?: false)
  end

  defp publish!(draft) do
    {:ok, published} =
      Incident.update(
        draft,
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

  defp new_episode!(alert, opened_at) do
    Repo.query!(
      "UPDATE alerts SET first_failed_at = $1, resolved_at = $2 WHERE id = $3",
      [
        DateTime.to_naive(opened_at),
        DateTime.to_naive(DateTime.shift(opened_at, minute: 30)),
        Ecto.UUID.dump!(alert.id)
      ]
    )
  end

  defp incident_attrs(alert) do
    %{
      alert_id: alert.id,
      opened_at: alert.first_failed_at,
      resolved_at: alert.resolved_at,
      mttr_seconds: DateTime.diff(alert.resolved_at, alert.first_failed_at, :second),
      rule_module: @rule,
      scope_key: alert.service_name,
      series_key: @rule <> "|" <> alert.service_name,
      severity_peak: alert.severity,
      category: alert.category
    }
  end

  describe "one draft per episode" do
    test "a re-resolve inside the same episode returns the existing draft" do
      alert = create_alert()

      assert {:ok, first} = perform(alert)
      assert {:ok, second} = perform(alert)

      assert second.id == first.id
      assert [only] = drafts_for(alert.id)
      assert only.id == first.id
    end

    test "the draft carries the rule, scope and series the queue groups on" do
      alert = create_alert()

      assert {:ok, draft} = perform(alert)

      assert draft.rule_module == @rule
      assert draft.scope_key == "server6"
      assert draft.series_key == @rule <> "|server6"
      assert draft.opened_at == @opened_at
      assert draft.recurrence_count == 0
    end

    test "a genuinely new episode gets its own draft while the series is unwritten" do
      alert = create_alert()
      assert {:ok, first} = perform(alert)

      # A re-open rewrites `first_failed_at`; that is a new episode.
      new_opened_at = DateTime.shift(@opened_at, hour: 3)
      new_episode!(alert, new_opened_at)

      assert {:ok, second} = perform(alert)

      assert second.id != first.id
      assert length(drafts_for(alert.id)) == 2
      assert second.series_key == first.series_key
    end
  end

  describe "recurrence collapse" do
    test "an episode after a write-up is recorded discarded, not queued, and counted" do
      alert = create_alert()
      assert {:ok, draft} = perform(alert)
      anchor = publish!(draft)

      new_opened_at = DateTime.shift(@opened_at, hour: 3)
      new_episode!(alert, new_opened_at)

      assert {:ok, recurrence} = perform(alert)

      assert recurrence.id != anchor.id
      assert recurrence.status == :discarded
      assert recurrence.discarded_reason == "recurred"
      assert recurrence.superseded_by_id == anchor.id
      assert recurrence.opened_at == new_opened_at
      assert drafts_for(alert.id) == []

      {:ok, reloaded} = Incident.get(anchor.id, authorize?: false)
      assert reloaded.recurrence_count == 1
      assert reloaded.last_recurred_at == DateTime.shift(new_opened_at, minute: 30)

      assert reloaded.draft_markdown =~ "## Timeline"
      assert reloaded.draft_markdown =~ "recurred — warning, 30m 0s (episode 1)"
    end

    test "the same recurrence episode resolving again does not count twice" do
      alert = create_alert()
      assert {:ok, draft} = perform(alert)
      anchor = publish!(draft)

      new_episode!(alert, DateTime.shift(@opened_at, hour: 3))
      assert {:ok, first} = perform(alert)
      assert {:ok, second} = perform(alert)

      assert second.id == first.id

      {:ok, reloaded} = Incident.get(anchor.id, authorize?: false)
      assert reloaded.recurrence_count == 1
    end

    test "a dismissed series absorbs recurrences the same way" do
      alert = create_alert()
      assert {:ok, draft} = perform(alert)

      {:ok, anchor} =
        Incident.update(
          draft,
          %{status: :discarded, discarded_reason: "no incident: threshold too tight"},
          authorize?: false
        )

      new_episode!(alert, DateTime.shift(@opened_at, hour: 3))

      assert {:ok, recurrence} = perform(alert)
      assert recurrence.superseded_by_id == anchor.id

      {:ok, reloaded} = Incident.get(anchor.id, authorize?: false)
      assert reloaded.recurrence_count == 1
    end

    test "the rendered timeline stops at the cap while the count keeps moving" do
      alert = create_alert()
      assert {:ok, draft} = perform(alert)
      anchor = publish!(draft)

      {:ok, _} = Incident.update(anchor, %{recurrence_count: 20}, authorize?: false)
      {:ok, capped} = Incident.get(anchor.id, authorize?: false)

      new_episode!(alert, DateTime.shift(@opened_at, hour: 3))
      assert {:ok, _recurrence} = perform(alert)

      {:ok, reloaded} = Incident.get(anchor.id, authorize?: false)
      assert reloaded.recurrence_count == 21
      refute reloaded.draft_markdown =~ "recurred"
      assert capped.draft_markdown == reloaded.draft_markdown
    end
  end

  describe "the database invariant" do
    test "a second draft for the same episode is refused" do
      alert = create_alert()
      attrs = incident_attrs(alert)

      assert {:ok, _draft} = Incident.create(attrs, authorize?: false)
      assert {:error, _reason} = Incident.create(attrs, authorize?: false)

      assert length(drafts_for(alert.id)) == 1
    end

    test "the partial unique index exists and only covers drafts" do
      %{rows: rows} =
        Repo.query!("""
        SELECT indexdef
        FROM pg_indexes
        WHERE tablename = 'incidents'
          AND indexname = 'incidents_one_draft_per_episode'
        """)

      assert [[indexdef]] = rows
      assert indexdef =~ "UNIQUE"
      assert indexdef =~ "status = 'draft'"
    end
  end

  describe "severity mapping (2026-12-12 hardening)" do
    test "an :info alert drafts with severity_peak :warning instead of failing validation" do
      alert = create_alert(severity: :info)

      assert {:ok, draft} = perform(alert)
      assert draft.severity_peak == :warning
    end

    test "an :info episode in an anchored series collapses instead of crashing" do
      alert = create_alert()
      assert {:ok, draft} = perform(alert)
      published = publish!(draft)

      later_opened = DateTime.shift(@opened_at, day: 1)
      new_episode!(alert, later_opened)

      Repo.query!("UPDATE alerts SET severity = 'info' WHERE id = $1", [
        Ecto.UUID.dump!(alert.id)
      ])

      assert {:ok, episode} = perform(alert)
      assert episode.status == :discarded
      assert episode.discarded_reason == "recurred"
      assert episode.severity_peak == :warning

      refreshed = Ash.get!(Incident, published.id, authorize?: false)
      assert refreshed.recurrence_count == 1
    end
  end
end
