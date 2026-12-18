defmodule OpsCenter.Agent.Memory.IncidentMemoryTest do
  @moduledoc """
  Phase 4 (2026-12-11): a published post-mortem feeds Recollect document memory
  live, so the fleet's semantic search sees an incident the moment the review
  lands — not at the next ops_center build. Shadow reviews and dismissals are
  not documents; a recurrence updates the existing document instead of
  duplicating it.
  """
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import Ecto.Query

  alias OpsCenter.Agent.Memory.IncidentMemoryWorker
  alias OpsCenter.Domain.Incident
  alias OpsCenter.Factory
  alias OpsCenter.Incidents
  alias OpsCenter.Repo
  alias Recollect.Schema.Document

  @series "Elixir.OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh|server6"
  @t0 ~U[2026-12-01 10:00:00Z]

  @markdown """
  # 2026-12-01 — Meilisearch memory pressure on server6

  **Status:** resolved
  **User impact:** none observed; search stayed available.
  **Duration:** 4 minutes
  **Manifest items:** none identified
  **Playbook rules touched:** none identified

  ## Summary

  The rule measured reclaimable page cache as pressure and resolved.

  ## Timeline

  - 10:00 the alert fired
  - 10:04 the alert resolved

  ## Root cause

  The rule counted reclaimable page cache as anonymous memory use.

  ## Contributing factors

  MemoryHigh was pinned with no headroom.

  ## What we changed

  Nothing yet — see Follow-ups.

  ## What we learned

  A threshold that fires on reclaimable memory trains responders to ignore it.

  ## Follow-ups

  **Filed:** B-4001 — Re-gate the rule on anonymous memory.
  """

  defp draft(attrs \\ %{}) do
    alert = Factory.create!(:alert, %{})
    [rule, scope] = String.split(@series, "|", parts: 2)

    {:ok, incident} =
      Incident.create(
        Map.merge(
          %{
            alert_id: alert.id,
            opened_at: @t0,
            resolved_at: DateTime.shift(@t0, minute: 1),
            mttr_seconds: 60,
            rule_module: rule,
            scope_key: scope,
            series_key: @series,
            severity_peak: :warning,
            draft_markdown: "# Incident\n\n## Timeline\n\n- boot",
            project_id: alert.project_id,
            category: :capacity
          },
          attrs
        ),
        authorize?: false
      )

    incident
  end

  defp publish!(incident) do
    {:ok, published, _siblings} = Incidents.publish(incident, @markdown, %{kind: :human})
    published
  end

  defp sync(incident) do
    IncidentMemoryWorker.perform(%Oban.Job{args: %{"incident_id" => incident.id}})
  end

  defp doc_for(incident) do
    Repo.one(from(d in Document, where: d.source_id == ^IncidentMemoryWorker.source_id(incident.id)))
  end

  test "publishing enqueues exactly one memory sync" do
    incident = draft()

    published = publish!(incident)

    assert published.status == :published
    assert_enqueued(worker: IncidentMemoryWorker, args: %{incident_id: incident.id})
  end

  test "a shadow review is not a document yet" do
    incident = draft()

    {:ok, _shadow, _siblings} =
      Incidents.shadow_review(incident, @markdown, %{kind: :agent, id: nil})

    refute_enqueued(worker: IncidentMemoryWorker, args: %{incident_id: incident.id})
  end

  test "a dismissal is not a document" do
    incident = draft()

    {:ok, _dismissed, _siblings} =
      Incidents.dismiss(incident, "rule noise, no user impact", %{kind: :agent, id: nil})

    refute_enqueued(worker: IncidentMemoryWorker, args: %{incident_id: incident.id})
  end

  test "the worker ingests the published write-up under incident:<id>" do
    published = publish!(draft())

    assert :ok = sync(published)

    doc = doc_for(published)
    assert doc
    assert doc.source_type == "manual"
    assert doc.title == "2026-12-01 — Meilisearch memory pressure on server6"
    assert doc.content =~ "## Root cause"
    assert doc.metadata["kind"] == "incident"
    assert doc.metadata["series_key"] == @series
    assert doc.metadata["follow_ups"] == []
  end

  test "the worker skips a draft (a review a human has not published)" do
    incident = draft()

    assert :ok = sync(incident)
    refute doc_for(incident)
  end

  test "unpublishing removes the indexed document" do
    published = publish!(draft())

    assert :ok = sync(published)
    assert doc_for(published)

    assert {:ok, reverted} = Incidents.unpublish(published)
    assert reverted.status == :draft
    assert_enqueued(worker: IncidentMemoryWorker, args: %{incident_id: published.id})

    assert :ok = sync(reverted)
    refute doc_for(published)
  end

  test "a draft with no document is a no-op reconcile" do
    incident = draft()

    assert :ok = sync(incident)
    assert :ok = sync(incident)
    refute doc_for(incident)
  end

  test "the worker skips a deleted row gracefully" do
    assert :ok =
             IncidentMemoryWorker.perform(%Oban.Job{
               args: %{"incident_id" => Ecto.UUID.generate()}
             })
  end

  test "the worker is idempotent on the incident:<id> source id" do
    published = publish!(draft())

    assert :ok = sync(published)
    assert :ok = sync(published)

    count =
      Repo.aggregate(
        from(d in Document,
          where: d.source_id == ^IncidentMemoryWorker.source_id(published.id)
        ),
        :count
      )

    assert count == 1
  end

  test "a recurrence updates the published document, it does not create a second one" do
    published = publish!(draft())

    assert :ok = sync(published)
    before = doc_for(published)

    alert = Factory.create!(:alert, %{})
    opened_at = DateTime.shift(@t0, day: 1)

    episode_attrs = %{
      alert_id: alert.id,
      opened_at: opened_at,
      resolved_at: DateTime.shift(opened_at, minute: 2),
      mttr_seconds: 120,
      rule_module: published.rule_module,
      scope_key: published.scope_key,
      series_key: published.series_key,
      severity_peak: :warning,
      project_id: alert.project_id,
      category: :capacity
    }

    assert {:ok, {:recorded, _episode, anchor}} =
             Incidents.collapse_recurrence(published, episode_attrs)

    assert anchor.recurrence_count == 1

    assert_enqueued(worker: IncidentMemoryWorker, args: %{incident_id: published.id})

    assert :ok = sync(anchor)
    after_doc = doc_for(published)

    assert after_doc.id == before.id
    assert after_doc.content =~ "recurred"
    assert after_doc.content_hash != before.content_hash
  end
end
