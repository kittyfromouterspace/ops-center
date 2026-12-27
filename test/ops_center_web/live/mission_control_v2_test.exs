defmodule OpsCenterWeb.MissionControlV2Test do
  @moduledoc """
  B-2495 phase (a): Mission Control leads with the status strip, the ranked
  situations and "needs you", built from situations / proposals / findings that
  already exist — no card re-derives an alert rule's threshold.
  """
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory
  alias OpsCenter.Insight.Situation

  defp situation!(attrs) do
    now = DateTime.utc_now()

    Situation.create!(
      Map.merge(
        %{
          key: "single:alerts:#{System.unique_integer([:positive])}",
          status: :open,
          rule: "single",
          rules: ["single"],
          members: [],
          member_count: 1,
          entities: [],
          projects: ["blog"],
          blast_radius: 1,
          evidence: [],
          first_seen_at: now,
          last_seen_at: now,
          score: 30,
          band: "P2",
          scorer_version: 4,
          factors: [
            %{
              "name" => "ownership",
              "value" => 1.0,
              "weight" => 0,
              "contribution" => 0.0,
              "state" => "unowned",
              "multiplier" => 1.0
            }
          ]
        },
        attrs
      ),
      authorize?: false
    )
  end

  test "the three new bands render, ranked by score, with ownership", %{conn: conn} do
    admin = Factory.create!(:admin)

    situation!(%{
      title: "third_app: `nxdomain` on 2 of 2 replica(s)",
      score: 41,
      band: "P2",
      ownership: "unowned"
    })

    situation!(%{
      title: "ash tenancy CVE across 3 projects",
      score: 30,
      band: "P2",
      ownership: "stalled"
    })

    situation!(%{title: "a quiet P4", score: 5, band: "P4", ownership: "unowned"})

    {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/")

    assert html =~ ~s(id="status-strip")
    assert html =~ "WORST P2"
    assert html =~ "Top situations"
    assert html =~ "Needs you"

    # Ranked by score: the unowned DNS situation is above the stalled one.
    {dns, _} = :binary.match(html, "nxdomain")
    {ash, _} = :binary.match(html, "ash tenancy CVE")
    assert dns < ash

    # P4 is a count, not a row; the stalled one is also listed under needs-you.
    refute html =~ "a quiet P4"
    assert html =~ "1 at P4"
    assert html =~ "Situations needing a person"

    # The roll-up moved to /missions (B-2495 b).
    assert html =~ ~s(id="all-missions-link")
  end

  # B-5404: the automation and change bands moved to Activity.
  test "phase (b): the automation and change bands render on Activity", %{
    conn: conn
  } do
    admin = Factory.create!(:admin)
    now = DateTime.utc_now()

    OpsCenter.Insight.Signal.create!(
      %{
        kind: :change,
        source_ref: "swap_attempts:#{System.unique_integer([:positive])}:end",
        entities: ["project:blog", "server:server4"],
        facts: %{
          "change" => "deploy",
          "placement" => "default",
          "previous_version" => "aaa111",
          "target_version" => "bbb222",
          "phase" => "ended",
          "outcome" => "succeeded"
        },
        observed_at: DateTime.shift(now, minute: -10)
      },
      authorize?: false
    )

    situation!(%{
      title: "blog 5xx right after a deploy",
      rule: "change_proximity",
      rules: ["change_proximity", "single"],
      score: 35,
      ownership: "unowned"
    })

    {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/activity?tab=automation")

    assert html =~ "Automation at work"
    assert html =~ ~s(id="automation")
    assert html =~ "No live claims"

    {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/activity")
    assert html =~ "What changed (24h)"
    assert html =~ "blog@server4"
    assert html =~ "default aaa111 → bbb222 (ended succeeded)"
    assert html =~ "Linked to a change"
  end

  test "phase (c): the fleet map shows each host, its projects and its worst band", %{conn: conn} do
    admin = Factory.create!(:admin)
    n = System.unique_integer([:positive])
    server = Factory.create!(:server, %{name: "fleet-srv-#{n}"})
    project = Factory.create!(:project, %{slug: "fleet-p-#{n}", name: "Fleet P #{n}"})

    OpsCenter.Domain.ReplicaState
    |> Ash.Changeset.for_create(
      :create,
      %{project_id: project.id, server_id: server.id, health: :ok},
      authorize?: false
    )
    |> Ash.create!()

    situation!(%{
      title: "fleet p #{n} is erroring",
      projects: [project.slug],
      entities: ["alert_type:all_replicas_down", "project:#{project.slug}"],
      band: "P2",
      score: 33,
      ownership: "unowned"
    })

    {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/")

    assert html =~ ~s(id="fleet-map")
    assert html =~ ~s(id="host-#{server.name}")
    assert html =~ project.slug
    assert html =~ "P2 · 1"
  end

  test "a running build shows on the automation band with its step", %{conn: conn} do
    admin = Factory.create!(:admin)
    p = Factory.create!(:project, %{slug: "bq-#{System.unique_integer([:positive])}"})

    Ash.Seed.seed!(OpsCenter.Domain.BuildQueue, %{
      project_id: p.id,
      source_ref: "d3c3948758d2",
      source_branch: "main",
      status: :building,
      current_step: "toolchain"
    })

    {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/activity?tab=automation")
    refute html =~ "No builds running"
    assert html =~ "building · toolchain"
  end

  test "an empty board renders its empty states", %{conn: conn} do
    admin = Factory.create!(:admin)
    {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/")

    assert html =~ "NO SITUATIONS"
    assert html =~ "No open situations above P4"
    assert html =~ "Approvals waiting"

    # (b) step 3: the bands that re-derived alert-rule thresholds are gone;
    # paused intents moved under needs-you.
    refute html =~ "needs attention right now"
    refute html =~ "forward-looking signals"
    refute html =~ "Drifted replicas"
    refute html =~ "DRIFT ×"
    assert html =~ "Paused missions"

    {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/activity")
    assert html =~ "No changes in 24 hours"
    {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/activity?tab=automation")
    assert html =~ "No proposals in 7 days"
  end
end
