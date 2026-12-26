defmodule OpsCenterWeb.IncidentLiveTest do
  @moduledoc """
  The human half of the two review gates (2026-12-10).

  Gate A: an agent's shadow review is visible as such, with the follow-ups it
  filed, and a human publishes it with one click — collapsing the series'
  siblings through `OpsCenter.Incidents`, not a bare status update.

  Gate B: an agent-published write-up is reversible from the same page.
  """
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Incident
  alias OpsCenter.Domain.IncidentReview
  alias OpsCenter.Factory

  @series "Elixir.OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh|server6"
  @t0 ~U[2026-12-01 10:00:00Z]

  @markdown """
  # 2026-12-01 — Meilisearch memory pressure on server6

  **Status:** resolved
  **User impact:** none observed; search stayed available.
  **Duration:** 4 minutes
  **Manifest items:** meili-sharded-serving
  **Playbook rules touched:** M8

  ## Summary

  Meilisearch reclaimed page cache under MemoryHigh and the rule resolved.

  ## Timeline

  - 10:00 the alert fired
  - 10:04 the alert resolved

  ## Root cause

  The rule measured reclaimable page cache as pressure.

  ## Contributing factors

  MemoryHigh was pinned with no headroom.

  ## What we changed

  Documented the measurement gap.

  ## What we learned

  A threshold that fires on reclaimable memory trains responders to ignore it.

  ## Follow-ups

  Retire or re-gate the rule on anonymous memory.
  """

  defp draft(opened_at) do
    alert = Factory.create!(:alert)

    {:ok, incident} =
      Incident.create(
        %{
          alert_id: alert.id,
          opened_at: opened_at,
          resolved_at: DateTime.shift(opened_at, minute: 1),
          mttr_seconds: 60,
          rule_module: "Elixir.OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh",
          scope_key: "server6",
          series_key: @series,
          severity_peak: :warning,
          draft_markdown: "# Incident\n\n## Timeline\n\n- boot",
          project_id: alert.project_id,
          category: :capacity
        },
        authorize?: false
      )

    incident
  end

  defp shadow_review!(primary) do
    IncidentReview
    |> Ash.ActionInput.for_action(
      :record,
      %{
        series_key: @series,
        primary_incident_id: primary.id,
        expected_draft_count: 1,
        outcome: "incident",
        markdown: @markdown,
        follow_ups: [
          %{
            kind: "detection",
            title: "Re-gate MeilisearchMemoryHigh on MemAvailable",
            acceptance: "At most two firings a week for a month with no user impact."
          }
        ]
      },
      authorize?: false
    )
    |> Ash.run_action()
  end

  defp incident!(id), do: Ash.get!(Incident, id, authorize?: false)

  test "shows an agent shadow review and its filed follow-ups", %{conn: conn} do
    admin = Factory.create!(:admin)
    primary = draft(@t0)

    assert {:ok, result} = shadow_review!(primary)
    assert [%{"number" => number}] = result["follow_ups"]

    {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/incidents/#{primary.id}")

    assert html =~ "written by agent"
    assert html =~ "Follow-ups filed"
    assert html =~ number
    assert html =~ "Publish"
  end

  test "a human publish collapses the series' sibling drafts", %{conn: conn} do
    admin = Factory.create!(:admin)
    primary = draft(@t0)
    sibling = draft(DateTime.shift(@t0, hour: 1))

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/incidents/#{primary.id}")

    html = view |> element("button", "Publish") |> render_click()

    assert html =~ "Incident published"
    assert html =~ "duplicate drafts superseded"

    published = incident!(primary.id)
    assert published.status == :published
    assert published.published_at
    assert published.reviewed_by_kind == :human

    collapsed = incident!(sibling.id)
    assert collapsed.status == :discarded
    assert collapsed.superseded_by_id == primary.id
  end

  test "publishing an unedited agent review keeps the agent attribution", %{conn: conn} do
    admin = Factory.create!(:admin)
    primary = draft(@t0)

    assert {:ok, _} = shadow_review!(primary)

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/incidents/#{primary.id}")

    assert view |> element("button", "Publish") |> render_click() =~ "Incident published"

    published = incident!(primary.id)
    assert published.status == :published
    assert published.reviewed_by_kind == :agent
    assert published.reviewed_by_user_id
  end

  test "a published write-up can be returned to draft", %{conn: conn} do
    admin = Factory.create!(:admin)
    primary = draft(@t0)

    assert {:ok, _} = shadow_review!(primary)

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/incidents/#{primary.id}")

    view |> element("button", "Publish") |> render_click()
    html = view |> element("button", "Unpublish") |> render_click()

    assert html =~ "Incident returned to draft"
    assert incident!(primary.id).status == :draft
  end

  test "publishing from a page opened before an agent shadow review landed is refused", %{
    conn: conn
  } do
    admin = Factory.create!(:admin)
    primary = draft(@t0)

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/incidents/#{primary.id}")

    # The agent's shadow review lands while the human's page is open.
    assert {:ok, _} = shadow_review!(primary)

    html = view |> element("button", "Publish") |> render_click()
    assert html =~ "changed since you opened it"

    # The stale snapshot did not overwrite the agent's prose.
    assert incident!(primary.id).status == :draft
    assert incident!(primary.id).draft_markdown =~ "## Root cause"
  end

  test "a pending agent dismissal is shown and confirmed with its reason preserved", %{
    conn: conn
  } do
    admin = Factory.create!(:admin)
    primary = draft(@t0)

    assert {:ok, _} =
             IncidentReview
             |> Ash.ActionInput.for_action(
               :record,
               %{
                 series_key: @series,
                 primary_incident_id: primary.id,
                 expected_draft_count: 1,
                 outcome: "no_incident",
                 dismiss_reason: "fired on reclaimable cache, no user impact",
                 follow_ups: [
                   %{
                     kind: "detection",
                     title: "Re-gate on anonymous memory",
                     acceptance: "Rule uses MemAvailable."
                   }
                 ]
               },
               authorize?: false
             )
             |> Ash.run_action()

    {:ok, view, html} = conn |> log_in_user(admin) |> live(~p"/incidents/#{primary.id}")

    assert html =~ "pending dismissal"
    assert html =~ "no incident: fired on reclaimable cache"

    html = view |> element("button", "Confirm dismissal") |> render_click()
    assert html =~ "Incident discarded"

    dismissed = incident!(primary.id)
    assert dismissed.status == :discarded
    assert dismissed.discarded_reason == "no incident: fired on reclaimable cache, no user impact"
  end

  test "discard then undismiss returns the series to draft", %{conn: conn} do
    admin = Factory.create!(:admin)
    primary = draft(@t0)

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/incidents/#{primary.id}")

    html = view |> element("button", "Discard") |> render_click()
    assert html =~ "Incident discarded"
    assert incident!(primary.id).status == :discarded

    html = view |> element("button", "Undismiss") |> render_click()
    assert html =~ "Dismissal reversed"
    assert incident!(primary.id).status == :draft
  end

  # B-5396: the draft textarea had a change event but no name and no form, so
  # the browser refused to send it and Publish stored the unedited draft.
  describe "editing the draft" do
    @edited "# Incident\n\n## Timeline\n\n- boot\n- edited by a person"

    setup %{conn: conn} do
      primary = draft(@t0)

      {:ok, view, _html} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/incidents/#{primary.id}")

      view |> element("#draft-edit") |> render_click()
      %{view: view, primary: primary}
    end

    test "the editor is a form with a named field and a button", %{view: view} do
      assert has_element?(view, ~s(form#draft-form textarea[name="draft"]))
      assert has_element?(view, ~s(button[type="submit"][form="draft-form"]))
    end

    test "typing reaches the page, and Publish stores the edited text", %{
      view: view,
      primary: primary
    } do
      view |> form("#draft-form", %{"draft" => @edited}) |> render_change()
      view |> form("#draft-form", %{"draft" => @edited}) |> render_submit()

      refute has_element?(view, "#draft-form")
      assert has_element?(view, "#draft-text", "edited by a person")
      assert has_element?(view, "#draft-unpublished")
      # Nothing is stored before Publish.
      refute incident!(primary.id).draft_markdown =~ "edited by a person"

      view |> element("#draft-publish") |> render_click()

      published = incident!(primary.id)
      assert published.status == :published
      assert published.draft_markdown =~ "edited by a person"
      refute has_element?(view, "#draft-unpublished")
    end

    test "cancel drops the edits", %{view: view} do
      view |> form("#draft-form", %{"draft" => @edited}) |> render_change()
      view |> element("#draft-cancel") |> render_click()

      refute has_element?(view, "#draft-text", "edited by a person")
      refute has_element?(view, "#draft-unpublished")
    end
  end
end
