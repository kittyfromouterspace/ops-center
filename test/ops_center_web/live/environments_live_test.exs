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

  describe "promote panel" do
    defp promotable_pair! do
      t = test_project!()

      l =
        Factory.create!(:project, %{
          slug: "shop",
          name: "Shop",
          domain: "shop.example.org",
          domains: []
        })

      {:ok, _} = Environments.link(t.slug, l.slug)
      server = Factory.create!(:server)
      hash = String.duplicate("e", 64)

      OpsCenter.Domain.BuildArtifact.create!(
        %{project_id: t.id, artifact_hash: hash, artifact_kind: :tarball, status: :ready},
        authorize?: false
      )

      OpsCenter.Domain.SwapAttempt
      |> Ash.Changeset.for_create(
        :start,
        %{project_id: t.id, server_id: server.id, placement_name: "web", target_version: hash},
        authorize?: false
      )
      |> Ash.create!()
      |> Ash.Changeset.for_update(:end_attempt, %{outcome: :converged}, authorize?: false)
      |> Ash.update!()

      {t, l, hash}
    end

    test "lists builds test ran and files a promote", %{conn: conn} do
      {_t, _l, hash} = promotable_pair!()
      {:ok, view, _} = live(conn, ~p"/missions/shop/environments")

      assert has_element?(view, ~s{[data-candidate="#{hash}"]})
      html = view |> element(~s{[data-candidate="#{hash}"] button}) |> render_click()
      assert html =~ "Filed for approval"

      assert [%{tool_args: %{"version" => ^hash}}] =
               AgentActionProposal
               |> Ash.Query.filter(tool_name == "promote_to_live")
               |> Ash.read!(authorize?: false)
    end

    test "a secret live lacks is shown and blocks", %{conn: conn} do
      {_t, _l, hash} = promotable_pair!()

      OpsCenter.Domain.ContainerBinding
      |> Ash.Changeset.for_create(:create, %{
        project_slug: "shop_test",
        env_var_name: "STRIPE_SECRET",
        secret_service: "shop_test",
        secret_key: "stripe_secret",
        is_active: true
      })
      |> Ash.create!(authorize?: false)

      {:ok, view, _} = live(conn, ~p"/missions/shop_test/environments")
      assert has_element?(view, "[data-drift]", "STRIPE_SECRET")
      assert has_element?(view, ~s{[data-candidate="#{hash}"] button[disabled]})
    end
  end

  describe "refresh panel" do
    test "a linked pair shows the refresh panel with the coverage verdict", %{conn: conn} do
      t = test_project!()

      l =
        Factory.create!(:project, %{
          slug: "shop",
          name: "Shop",
          domain: "shop.example.org",
          domains: []
        })

      {:ok, _} = Environments.link(t.slug, l.slug)

      {:ok, view, _} = live(conn, ~p"/missions/shop_test/environments")
      assert has_element?(view, "[data-refresh]")
      # No build with rules yet: the button is disabled and says why.
      assert has_element?(view, "[data-refresh] button[disabled]")
      assert render(view) =~ "Refresh test from live"
    end
  end
end
