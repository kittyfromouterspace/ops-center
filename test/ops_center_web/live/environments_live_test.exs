defmodule OpsCenterWeb.EnvironmentsLiveTest do
  @moduledoc """
  B-5261: the go-live wizard (and its reverse, add a test environment) at
  /missions/:slug/environments, and the readiness checklist once a pair exists.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Environments
  alias OpsCenter.Factory

  require Ash.Query

  setup %{conn: conn} do
    admin = Factory.create!(:admin)
    %{conn: log_in_user(conn, admin), admin: admin}
  end

  defp test_project! do
    Factory.create!(:project, %{
      slug: "shop_test",
      name: "Shop test",
      domain: "test.shop.example.org",
      domains: [],
      target_servers: ["alpha", "beta"],
      environment: :test
    })
  end

  defp proposals, do: AgentActionProposal |> Ash.Query.filter(tool_name == "go_live") |> Ash.read!(authorize?: false)

  test "a test project without live offers go-live with derived defaults", %{conn: conn} do
    test_project!()
    {:ok, view, html} = live(conn, ~p"/missions/shop_test/environments")

    assert html =~ "Go live"
    assert has_element?(view, ~s{input[name="plan[slug]"][value="shop"]})
    assert has_element?(view, ~s{input[name="plan[domain]"][value="shop.example.org"]})
  end

  test "editing shows problems; submitting a good plan files it for approval", %{conn: conn} do
    test_project!()
    {:ok, view, _} = live(conn, ~p"/missions/shop_test/environments")

    html = view |> form("#go-live-form", plan: %{slug: "shop_test"}) |> render_change()
    assert html =~ "is taken"
    assert has_element?(view, "#go-live-submit[disabled]")

    view |> form("#go-live-form", plan: %{slug: "shop"}) |> render_change()
    html = view |> form("#go-live-form", plan: %{slug: "shop"}) |> render_submit()

    assert html =~ "Filed for approval"

    assert [%{status: :awaiting_approval, tool_args: %{"plan" => %{"slug" => "shop"}}}] =
             proposals()
  end

  test "a live project without test offers add test", %{conn: conn} do
    Factory.create!(:project, %{
      slug: "blog",
      name: "Blog",
      domain: "blog.example.org",
      domains: [],
      target_servers: ["alpha"],
      environment: :live
    })

    {:ok, view, html} = live(conn, ~p"/missions/blog/environments")
    assert html =~ "Add test environment"
    assert has_element?(view, ~s{input[name="plan[slug]"][value="blog_test"]})
  end

  test "a linked pair shows the readiness checklist of live", %{conn: conn} do
    t = test_project!()

    l =
      Factory.create!(:project, %{
        slug: "shop",
        name: "Shop",
        domain: "shop.example.org",
        domains: []
      })

    {:ok, _} = Environments.link(t.slug, l.slug)

    {:ok, view, html} = live(conn, ~p"/missions/shop_test/environments")
    assert html =~ "Readiness"
    assert has_element?(view, "[data-check=provisioned]")
    refute has_element?(view, "#go-live-form")
  end

  test "a viewer who is not an operator is sent back", %{conn: conn} do
    test_project!()
    member = Factory.create!(:user)
    conn = log_in_user(conn, member)

    assert {:error, {_, %{to: "/missions/shop_test"}}} =
             live(conn, ~p"/missions/shop_test/environments")
  end
end
