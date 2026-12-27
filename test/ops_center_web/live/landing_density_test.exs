defmodule OpsCenterWeb.LandingDensityTest do
  @moduledoc """
  B-5404 step 1: Mission Control answers "is anything wrong, and does it need
  me?" (status, Needs you counts, top 5 situations, fleet, release). The
  situations list, verdicts and agent agreement live on Alerts › Situations;
  changes, automation and traffic on Activity.
  """
  use OpsCenterWeb.ConnCase, async: false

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
          ownership: "unowned",
          scorer_version: 4,
          factors: []
        },
        attrs
      ),
      authorize?: false
    )
  end

  defp fleet_user! do
    prev = Application.get_env(:ops_center, :user_role_scope)
    Application.put_env(:ops_center, :user_role_scope, :fleet)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :user_role_scope, prev),
        else: Application.delete_env(:ops_center, :user_role_scope)
    end)

    Factory.create!(:user)
  end

  describe "Mission Control" do
    setup %{conn: conn}, do: %{conn: log_in_user(conn, Factory.create!(:admin))}

    test "every Needs you count is a link, zero counts included", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      for href <- [
            "/approvals",
            "/incidents?filter=unreviewed",
            "/alerts?tab=situations&owner=person",
            "/drift?filter=paused",
            "/alerts?tab=alerts&filter=ack-expiring",
            "/audit?filter=failed",
            "/logs?tab=findings&source=agent"
          ] do
        assert has_element?(view, ~s(#needs-you a[href="#{href}"])),
               "no Needs you link to #{href}"
      end
    end

    test "top situations: five at most, each a link, then All N situations", %{conn: conn} do
      situations = for n <- 1..7, do: situation!(%{title: "situation #{n}", score: 40 - n})

      {:ok, view, _html} = live(conn, ~p"/")

      for s <- Enum.take(situations, 5) do
        assert has_element?(
                 view,
                 ~s(#top-situations a[href="/alerts?tab=situations#situation-#{s.id}"])
               )
      end

      refute has_element?(view, "#top-situations", "situation 6")

      assert has_element?(
               view,
               ~s(#top-situations a[href="/alerts?tab=situations"]),
               "All 7 situations"
             )
    end

    test "the moved blocks are not on the landing page", %{conn: conn} do
      situation!(%{title: "label me"})
      {:ok, view, html} = live(conn, ~p"/")

      refute has_element?(view, "#fleet-traffic")
      refute has_element?(view, "#automation")
      refute has_element?(view, "#changes")
      refute has_element?(view, "#agreement")
      refute html =~ ~s(phx-submit="label")

      # Above the fold, as a proxy: at most five top-level sections.
      assert length(Regex.scan(~r/<section\b/, html)) <= 5
    end
  end

  describe "Alerts › Situations" do
    test "lists every open situation, P4 included, with the agreement summary", %{conn: conn} do
      s1 = situation!(%{title: "a loud one", band: "P1", score: 80})
      s4 = situation!(%{title: "a quiet P4", band: "P4", score: 5})

      {:ok, view, _html} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/alerts?tab=situations")

      assert has_element?(view, "#situation-#{s1.id}", "a loud one")
      assert has_element?(view, "#situation-#{s4.id}", "a quiet P4")
      assert has_element?(view, "#agreement")
    end

    test "owner=person shows only situations waiting on a person", %{conn: conn} do
      stalled = situation!(%{title: "stalled one", ownership: "stalled"})
      other = situation!(%{title: "owned one", ownership: "in_flight"})

      {:ok, view, _html} =
        conn
        |> log_in_user(Factory.create!(:admin))
        |> live(~p"/alerts?tab=situations&owner=person")

      assert has_element?(view, "#situation-#{stalled.id}")
      refute has_element?(view, "#situation-#{other.id}")
    end

    test "an admin labels a situation in words, after a confirm step", %{conn: conn} do
      s = situation!(%{title: "label me"})

      {:ok, view, _html} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/alerts?tab=situations")

      form = "#verdict-#{s.id}"

      for label <- ["Real problem", "Noise", "Duplicate", "Known issue", "Expected change"] do
        assert has_element?(view, "#{form} option", label)
      end

      refute has_element?(view, form, "true_positive")
      assert has_element?(view, "#{form} button[data-confirm]")
      # Recording and the flash in words: owner_labels_test.exs (it needs a
      # situation with member signals to cite).
    end

    test "a fleet operator who is not an admin sees no verdict form", %{conn: conn} do
      s = situation!(%{title: "label me"})
      {:ok, view, _html} = conn |> log_in_user(fleet_user!()) |> live(~p"/alerts?tab=situations")

      assert has_element?(view, "#situation-#{s.id}")
      refute has_element?(view, "#verdict-#{s.id}")
    end
  end

  describe "Activity" do
    setup %{conn: conn}, do: %{conn: log_in_user(conn, Factory.create!(:admin))}

    test "changes is the default tab, automation and traffic are tabs", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/activity")
      assert has_element?(view, "#changes")

      {:ok, view, _html} = live(conn, ~p"/activity?tab=automation")
      assert has_element?(view, "#automation")

      {:ok, view, _html} = live(conn, ~p"/activity?tab=traffic")
      assert has_element?(view, "#fleet-traffic")
    end

    test "is in a fleet operator's sidebar" do
      user = fleet_user!()

      hrefs =
        for s <- OpsCenterWeb.Nav.sections(user, OpsCenterWeb.Nav.load(user)),
            i <- s.items,
            do: i.href

      assert "/activity" in hrefs
    end
  end
end
