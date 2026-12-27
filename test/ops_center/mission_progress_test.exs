defmodule OpsCenter.MissionProgressTest do
  @moduledoc """
  B-3314: the progress dashboard must not read a project's whole backlog
  history to render 25 open tickets and 12 recently-closed ones.

  The panels list tickets from @panel_statuses only; the shipped history is
  covered by one count aggregate and the newest ship *events* (activities).
  These tests pin the observable behaviour of that split: ordering by ship
  event, complete counts despite the bounded read, and the approximate
  fallback for shipped tickets that predate the activity trail.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory
  alias OpsCenter.MissionProgress
  alias OpsCenter.Planning.BacklogItem

  defp project do
    Factory.create!(:project, %{
      slug: "progress-unit-#{System.unique_integer([:positive])}",
      name: "Progress Unit"
    })
  end

  defp ticket(%Project{slug: slug}, title, attrs \\ %{}) do
    defaults = %{title: title, status: :open, project_slugs: [slug]}
    Factory.create_ticket(Map.merge(defaults, attrs), authorize?: false)
  end

  defp ship!(item) do
    item
    |> Ash.Changeset.for_update(:ship, %{summary: "shipped for test"}, authorize?: false)
    |> Ash.update!()
  end

  test "closed is ordered by ship event and counted from the full history" do
    project = project()

    {:ok, old} = ticket(project, "Shipped first", %{number: "B-3001", impact: 2})
    {:ok, mid} = ticket(project, "Shipped second", %{number: "B-3002", impact: 3})
    {:ok, fresh} = ticket(project, "Shipped third", %{number: "B-3003", impact: 1})

    # Ship events are ordered by their usec timestamp; space them so the
    # ordering is deterministic.
    ship!(old)
    Process.sleep(2)
    ship!(mid)
    Process.sleep(2)
    ship!(fresh)

    dashboard = MissionProgress.dashboard(project)

    assert [%{title: "Shipped third"}, %{title: "Shipped second"}, %{title: "Shipped first"}] =
             dashboard.closed

    assert dashboard.counts.closed == 3
    refute Enum.any?(dashboard.closed, & &1.approximate?)
  end

  test "a shipped ticket with no activity row is filled by the approximate fallback" do
    project = project()

    {:ok, real} = ticket(project, "Shipped with trail", %{number: "B-3011"})
    ship!(real)

    # Legacy path: status flipped without going through the ship action, so
    # no BacklogActivity row exists for it.
    {:ok, legacy} = ticket(project, "Legacy shipped", %{number: "B-3012", status: :shipped})

    dashboard = MissionProgress.dashboard(project)
    by_title = Map.new(dashboard.closed, &{&1.title, &1})

    assert by_title["Shipped with trail"]
    refute by_title["Shipped with trail"].approximate?

    assert entry = by_title["Legacy shipped"]
    assert entry.approximate?
    assert entry.closed_at
  end

  test "open counts stay complete while the listed panel stays bounded" do
    project = project()

    for n <- 1..30 do
      ticket(project, "Open #{n}", %{number: "B-40#{n}", impact: 1})
    end

    dashboard = MissionProgress.dashboard(project)

    assert dashboard.counts.open == 30
    assert length(dashboard.open) == 25
  end
end
