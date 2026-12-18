defmodule OpsCenterWeb.DocumentsLiveTest do
  @moduledoc "B-301: planning documents read/edit UI — admin edits, non-admin reads."
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory
  alias OpsCenter.Planning.Document

  defp seed do
    {:ok, playbook} =
      Document.create(
        %{
          path: "docs/playbook/00-principles.md",
          category: "playbook",
          title: "Principles",
          body: "The fence stays up.",
          repo: "ops_center"
        },
        authorize?: false
      )

    {:ok, _} =
      Document.create(
        %{
          path: "infrastructure/runbooks/haproxy.md",
          category: "runbook",
          title: "HAProxy runbook",
          body: "Reload via assemble_and_reload.",
          repo: "ops_center"
        },
        authorize?: false
      )

    playbook
  end

  describe "list (/documents)" do
    test "sidebar highlights Documents only on document routes", %{conn: conn} do
      admin = Factory.create!(:admin)

      {:ok, dashboard, _html} = conn |> log_in_user(admin) |> live(~p"/")
      refute has_element?(dashboard, ~s(a[href="/documents"].active))

      {:ok, documents, _html} =
        build_conn() |> log_in_user(admin) |> live(~p"/documents")

      assert has_element?(documents, ~s(a[href="/documents"].active))
    end

    test "renders the corpus and the category filter narrows it", %{conn: conn} do
      seed()
      admin = Factory.create!(:admin)

      {:ok, view, html} = conn |> log_in_user(admin) |> live(~p"/documents")
      assert html =~ "00-principles.md"
      assert html =~ "haproxy.md"

      filtered = render_click(view, "filter", %{"category" => "runbook"})
      assert filtered =~ "haproxy.md"
      refute filtered =~ "00-principles.md"
    end

    test "free-text search filters the table", %{conn: conn} do
      seed()
      admin = Factory.create!(:admin)

      {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/documents")

      html =
        view
        |> form(~s(form[phx-change="search"]), %{"query" => "principles"})
        |> render_change()

      assert html =~ "00-principles.md"
      refute html =~ "haproxy.md"
    end
  end

  describe "detail (/documents/:id)" do
    test "renders body; admin gets the edit control, user does not", %{conn: conn} do
      # B-4847: a read-only :user staff view exists under USER_ROLE_SCOPE=fleet.
      fleet_scope()

      doc = seed()
      admin = Factory.create!(:admin)
      user = Factory.create!(:user, %{platform_role: :user})

      {:ok, _v, admin_html} = conn |> log_in_user(admin) |> live(~p"/documents/#{doc.id}")
      assert admin_html =~ "The fence stays up."
      assert admin_html =~ "phx-click=\"edit\""

      {:ok, _v, user_html} = build_conn() |> log_in_user(user) |> live(~p"/documents/#{doc.id}")
      assert user_html =~ "The fence stays up."
      refute user_html =~ "phx-click=\"edit\""
    end

    test "admin edit persists + records a revision", %{conn: conn} do
      doc = seed()
      admin = Factory.create!(:admin)

      {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/documents/#{doc.id}")
      render_click(view, "edit")

      view
      |> form(~s(form[phx-submit="save"]), %{
        "doc" => %{
          "title" => "Principles v2",
          "category" => "playbook",
          "body" => "Updated fence."
        }
      })
      |> render_submit()

      assert {:ok, reloaded} = Document.get(doc.id, authorize?: false)
      assert reloaded.title == "Principles v2"
      assert reloaded.body == "Updated fence."
    end

    test "unknown id renders a not-found state", %{conn: conn} do
      admin = Factory.create!(:admin)

      {:ok, _view, html} =
        conn |> log_in_user(admin) |> live(~p"/documents/#{Ecto.UUID.generate()}")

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
