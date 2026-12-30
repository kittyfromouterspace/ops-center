defmodule OpsCenterWeb.DriftCronEdgeTest do
  @moduledoc """
  B-21: the edge's cron deny rules are visible on /platform before they act
  ("visibility before action"): the desired host+path prefixes, and each
  edge's live map state, read async so an unreachable edge cannot break the
  page.
  """
  use OpsCenterWeb.ConnCase, async: false

  import OpsCenter.CronFixtures
  import Phoenix.LiveViewTest

  alias OpsCenter.Factory

  test "lists non-public cron paths as refused, and not the public ones", %{conn: conn} do
    p = project!(%{domain: "shop.example.test"})
    cron!(p, %{name: "cleanup", path: "/api/cron/cleanup"})
    cron!(p, %{name: "open", path: "/api/cron/open", public: true})

    {:ok, view, html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/platform")

    assert html =~ "Edge: cron paths refused"
    assert html =~ "shop.example.test/api/cron/cleanup/"
    assert html =~ "cron:#{p.slug}/cleanup"
    refute html =~ "/api/cron/open"

    # The async edge read settles (no edges in the test fleet) without crashing.
    assert render_async(view) =~ "Edge: cron paths refused"
  end

  # B-21 review: a non-public cron with no derivable key is served by the
  # edge; /platform must say so instead of dropping it silently.
  test "a cron that can't be denied is shown as not enforcing", %{conn: conn} do
    p = project!(%{domain: "u.example.test"})
    cron!(p, %{name: "spacey", path: "/api/cron/a%20b"})

    {:ok, _view, html} =
      fn ->
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/platform")
      end
      |> ExUnit.CaptureLog.with_log()
      |> elem(0)

    assert html =~ "not enforcing"
    assert html =~ "#{p.slug}/spacey"
  end

  test "says so when nothing is declared", %{conn: conn} do
    {:ok, _view, html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/platform")
    assert html =~ "No non-public cron paths declared."
  end
end
