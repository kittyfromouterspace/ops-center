defmodule OpsCenterWeb.TrafficLiveTest do
  @moduledoc """
  B-3240 / B-3241: the Mission Control traffic strip and the per-project
  TRAFFIC tab, rendered from rollups written through the real pipeline
  (stubbed VictoriaLogs read → parse → aggregate → store).
  """

  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.ControlPlane.ConfigHash
  alias OpsCenter.Factory
  alias OpsCenter.Traffic

  defp seed_traffic!(slug) do
    [_, bucket] = Traffic.due_buckets(DateTime.utc_now())
    t = bucket |> DateTime.shift(second: 30) |> DateTime.to_iso8601()
    caps = "x.example|198.51.100.4|NZ|https://news.ycombinator.com/|Mozilla/5.0 Firefox/133"

    lines =
      for path <- ["/post/1", "/post/2", "/admin/slow"] do
        %{
          "_time" => t,
          "_msg" =>
            "162.158.1.1:4242 [29/Nov/2026:10:06:00.000] ft_https~ be_#{slug}/s4 0/0/1/20/25 200 500 - - --NI 1/1/0/0/0 0/0 " <>
              "{#{caps}} \"GET #{path} HTTP/1.1\""
        }
      end

    {:ok, _} =
      Traffic.rollup_bucket(bucket, hosts: ["server4"], query_fun: fn _, _, _ -> {:ok, lines} end)
  end

  # B-5404: the fleet strip moved from Mission Control to Activity › Traffic.
  describe "Activity › Traffic strip (B-3240)" do
    test "an empty fleet says so instead of drawing an empty chart", %{conn: conn} do
      {:ok, view, _html} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/activity?tab=traffic")

      assert has_element?(view, "#fleet-traffic")
      assert has_element?(view, "#fleet-traffic-empty")
    end

    test "each project with traffic is a tile linking to its TRAFFIC tab", %{conn: conn} do
      project =
        Factory.create!(:project, %{
          slug: "tv-#{System.unique_integer([:positive])}",
          name: "Traffic View"
        })

      seed_traffic!(project.slug)

      {:ok, view, html} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/activity?tab=traffic")

      assert has_element?(view, "#traffic-tile-fleet")

      assert has_element?(
               view,
               ~s|a#traffic-tile-#{project.slug}[href="/missions/#{project.slug}?tab=traffic"]|
             )

      assert html =~ "Traffic View"
      assert html =~ "1/288 buckets collected"
      refute has_element?(view, "#fleet-traffic-empty")
    end

    test "a slug with no project gets a plain tile, never a link to a missing mission", %{
      conn: conn
    } do
      seed_traffic!("ghost-#{System.unique_integer([:positive])}")

      {:ok, view, html} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/activity?tab=traffic")

      assert html =~ "(no project)"
      refute has_element?(view, ~s|a[href^="/missions/ghost-"]|)
    end

    test "a rollup broadcast re-reads the strip", %{conn: conn} do
      {:ok, view, _} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/activity?tab=traffic")

      assert has_element?(view, "#fleet-traffic-empty")

      seed_traffic!("late-#{System.unique_integer([:positive])}")
      send(view.pid, {:traffic, %{bucket: DateTime.utc_now()}})

      refute has_element?(view, "#fleet-traffic-empty")
    end
  end

  describe "project TRAFFIC tab (B-3241)" do
    test "a public project shows visitors, referrers and countries", %{conn: conn} do
      project =
        Factory.create!(:project, %{
          slug: "tvp-#{System.unique_integer([:positive])}",
          name: "Public"
        })

      seed_traffic!(project.slug)

      {:ok, view, _html} =
        conn
        |> log_in_user(Factory.create!(:admin))
        |> live(~p"/missions/#{project.slug}?tab=traffic")

      html = OpsCenterWeb.LiveAwait.await_html(view, :traffic)

      assert has_element?(view, "#traffic-panel")
      assert html =~ "public project — visitor view"
      assert html =~ "Peak visitors"
      assert html =~ "Top routes"
      assert html =~ "/post/:id"
      assert html =~ "news.ycombinator.com"
      assert html =~ "NZ"
      assert has_element?(view, "#traffic-data-table")
    end

    test "an internal project ranks routes by where the time goes, without visitor panels", %{
      conn: conn
    } do
      project =
        Factory.create!(:project, %{
          slug: "tvi-#{System.unique_integer([:positive])}",
          name: "Internal",
          audience: :internal
        })

      seed_traffic!(project.slug)

      {:ok, view, _html} =
        conn
        |> log_in_user(Factory.create!(:admin))
        |> live(~p"/missions/#{project.slug}?tab=traffic")

      html = OpsCenterWeb.LiveAwait.await_html(view, :traffic)

      assert html =~ "internal project — optimisation view"
      assert html =~ "Where the time goes"
      assert html =~ "Time served"
      refute html =~ "Referring sites"
      refute html =~ "Peak visitors"
    end

    test "switching the range re-reads at the coarser grain", %{conn: conn} do
      project = Factory.create!(:project, %{slug: "tvr-#{System.unique_integer([:positive])}"})

      {:ok, view, _} =
        conn
        |> log_in_user(Factory.create!(:admin))
        |> live(~p"/missions/#{project.slug}?tab=traffic")

      view |> element(~s|button[phx-value-range="7d"]|) |> render_click()
      assert OpsCenterWeb.LiveAwait.await_html(view, :traffic) =~ "Requests per hour"

      view |> element(~s|button[phx-value-range="1y"]|) |> render_click()
      assert OpsCenterWeb.LiveAwait.await_html(view, :traffic) =~ "Requests per day"
    end
  end

  test "audience defaults to public and does not move the config hash" do
    project = Factory.create!(:project, %{slug: "tva-#{System.unique_integer([:positive])}"})
    assert project.audience == :public

    {:ok, before} = ConfigHash.compute(project)

    {:ok, updated} =
      project
      |> Ash.Changeset.for_update(:update, %{audience: :internal}, authorize?: false)
      |> Ash.update(authorize?: false)

    assert updated.audience == :internal
    assert {:ok, ^before} = ConfigHash.compute(updated)
  end
end
