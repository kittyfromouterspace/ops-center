defmodule OpsCenterWeb.BacklogLiveTest do
  @moduledoc "B-290: backlog read/edit UI — admin edits, non-admin reads."
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogItem

  # B-5431: a new ticket names a mission.
  setup do
    Factory.create!(:project, %{slug: "fixture-m"})
    :ok
  end

  defp seed do
    {:ok, _} =
      Factory.create_ticket(
        %{number: "B-500", title: "Reconciler shadow", impact: 5, complexity: 2, status: :open},
        authorize?: false
      )

    {:ok, _} =
      Factory.create_ticket(
        %{
          number: "B-501",
          title: "Old meili approach",
          impact: 3,
          complexity: 4,
          status: :shipped
        },
        authorize?: false
      )

    :ok
  end

  describe "list (/backlog)" do
    test "renders the active queue and hides shipped by default", %{conn: conn} do
      seed()
      admin = Factory.create!(:admin)

      {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/backlog")

      assert html =~ "B-500"
      refute html =~ "B-501"
    end

    test "free-text search filters the table", %{conn: conn} do
      seed()
      admin = Factory.create!(:admin)

      {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/backlog")

      html =
        view
        |> form(~s(form[phx-change="search"]), %{"query" => "reconciler", "project" => ""})
        |> render_change()

      assert html =~ "B-500"
      refute html =~ "B-501 "
    end

    test "admin sees the New control; a user role does not", %{conn: conn} do
      # B-4847: a read-only :user staff view exists under USER_ROLE_SCOPE=fleet.
      fleet_scope()

      seed()
      admin = Factory.create!(:admin)
      user = Factory.create!(:user, %{platform_role: :user})

      {:ok, _v, admin_html} = conn |> log_in_user(admin) |> live(~p"/backlog")
      assert admin_html =~ "phx-click=\"toggle_new\""

      {:ok, _v, user_html} = build_conn() |> log_in_user(user) |> live(~p"/backlog")
      refute user_html =~ "phx-click=\"toggle_new\""
    end

    test "admin can file a new ticket and is routed to its detail", %{conn: conn} do
      admin = Factory.create!(:admin)

      {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/backlog")
      render_click(view, "toggle_new")

      view
      |> form(~s(form[phx-submit="create"]), %{
        "item" => %{
          "project_slugs" => "fixture-m",
          "number" => "B-510",
          "title" => "Fresh ticket",
          "impact" => "4",
          "complexity" => "2"
        }
      })
      |> render_submit()

      assert_redirect(view, ~p"/backlog/B-510")
      assert {:ok, item} = BacklogItem.by_number("B-510", authorize?: false)
      assert item.title == "Fresh ticket"
    end

    # B-5396: "not-a-number" was stored as a ticket number.
    test "a number that is not B-<digits> is refused with the reason", %{conn: conn} do
      {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/backlog")
      render_click(view, "toggle_new")

      view
      |> form("#new-ticket-form", %{
        "item" => %{
          "number" => "not-a-number",
          "title" => "Bad number",
          "project_slugs" => "fixture-m"
        }
      })
      |> render_submit()

      assert has_element?(view, "#new-ticket-error", "Number must look like B-123")

      assert {:ok, nil} =
               BacklogItem.by_number("not-a-number", authorize?: false, not_found_error?: false)
    end

    test "leaving the number out lets OpsCenter give the next one", %{conn: conn} do
      {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/backlog")
      render_click(view, "toggle_new")

      view
      |> form("#new-ticket-form", %{
        "item" => %{
          "number" => "",
          "title" => "Numbered by the server",
          "project_slugs" => "fixture-m"
        }
      })
      |> render_submit()

      {path, _flash} = assert_redirect(view)
      assert path =~ ~r{\A/backlog/B-\d+\z}
    end
  end

  describe "detail (/backlog/:number)" do
    test "renders body + admin gets edit/lifecycle controls", %{conn: conn} do
      seed()
      admin = Factory.create!(:admin)

      {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/backlog/B-500")

      assert html =~ "Reconciler shadow"
      assert html =~ "phx-click=\"edit\""
      assert html =~ "phx-submit=\"ship\""
    end

    test "user role sees the body but no edit/lifecycle controls", %{conn: conn} do
      # B-4847: a read-only :user staff view exists under USER_ROLE_SCOPE=fleet.
      fleet_scope()

      seed()
      user = Factory.create!(:user, %{platform_role: :user})

      {:ok, _view, html} = conn |> log_in_user(user) |> live(~p"/backlog/B-500")

      assert html =~ "Reconciler shadow"
      refute html =~ "phx-click=\"edit\""
      refute html =~ "phx-submit=\"ship\""
    end

    test "admin ship flips status and records the narrative", %{conn: conn} do
      seed()
      admin = Factory.create!(:admin)

      {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/backlog/B-500")

      view
      |> form(~s(form[phx-submit="ship"]), %{"summary" => "Shipped in commit abc"})
      |> render_submit()

      assert {:ok, item} = BacklogItem.by_number("B-500", authorize?: false)
      assert item.status == :shipped
    end

    test "admin edit persists changes", %{conn: conn} do
      seed()
      admin = Factory.create!(:admin)

      {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/backlog/B-500")
      render_click(view, "edit")

      view
      |> form(~s(form[phx-submit="save"]), %{
        "item" => %{
          "title" => "Renamed",
          "impact" => "4",
          "complexity" => "3",
          "family" => "x",
          "body" => "new body",
          "project_slugs" => ""
        }
      })
      |> render_submit()

      assert {:ok, item} = BacklogItem.by_number("B-500", authorize?: false)
      assert item.title == "Renamed"
      assert item.body == "new body"
    end

    test "unknown number renders a not-found state", %{conn: conn} do
      admin = Factory.create!(:admin)
      {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/backlog/B-999")
      assert html =~ "not found"
    end
  end

  defp fleet_scope do
    prev = Application.get_env(:ops_center, :user_role_scope)
    Application.put_env(:ops_center, :user_role_scope, :fleet)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :user_role_scope, prev),
        else: Application.delete_env(:ops_center, :user_role_scope)
    end)
  end
end
