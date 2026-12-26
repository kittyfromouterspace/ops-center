defmodule OpsCenterWeb.MissionsCreateTest do
  @moduledoc """
  B-5395: an admin can add a mission from the Missions page, and an empty
  Missions page says what to do first.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory

  @form "#mission-form"

  defp admin_view(conn, path \\ "/missions") do
    {:ok, view, _} = conn |> log_in_user_confirmed(create_admin()) |> live(path)
    view
  end

  defp params(server, extra \\ %{}) do
    Map.merge(
      %{
        "name" => "Shop",
        "slug" => "shop",
        "repo" => "git@github.com:example-org/shop.git",
        "stack" => "phoenix",
        "branch" => "main",
        "target_servers" => [server.name]
      },
      extra
    )
  end

  describe "the page header" do
    test "has a title and, for an admin, the action", %{conn: conn} do
      view = admin_view(conn)

      assert has_element?(view, "main h1", ~r/missions/i)
      assert has_element?(view, ~s(a#add-mission[href="/missions?new=1"]), "Add a mission")
      refute has_element?(view, @form)
    end

    test "a user who is not an admin gets neither the action nor the form", %{conn: conn} do
      conn = log_in_user(conn, create_user())

      {:ok, view, _} = live(conn, "/missions")
      refute has_element?(view, "#add-mission")

      {:ok, view, _} = live(conn, "/missions?new=1")
      refute has_element?(view, @form)
    end
  end

  describe "an empty Missions page" do
    test "shows an admin the first-run checklist", %{conn: conn} do
      view = admin_view(conn)

      assert has_element?(view, "#first-run")
      assert has_element?(view, ~s(#first-run-mission a[href="/missions?new=1"]))
      assert has_element?(view, "#first-run-server[data-done=false]")
      refute render(view) =~ "No missions registered"
    end

    test "tells everyone else, in a sentence, whom to ask", %{conn: conn} do
      {:ok, view, _} = conn |> log_in_user(create_user()) |> live("/missions")

      refute has_element?(view, "#first-run")
      assert has_element?(view, "#missions-empty", "No missions yet.")
    end

    test "the checklist goes away once there is a server and a mission", %{conn: conn} do
      Factory.create!(:server)
      Factory.create!(:project)

      refute conn |> admin_view() |> has_element?("#first-run")
    end
  end

  describe "the form" do
    test "opens from the action and closes with Cancel", %{conn: conn} do
      view = admin_view(conn)

      view |> element("#add-mission") |> render_click()
      assert_patch(view, "/missions?new=1")
      assert has_element?(view, @form)

      view |> element("#mission-form-cancel") |> render_click()
      assert_patch(view, "/missions")
      refute has_element?(view, @form)
    end

    test "offers the registered servers and the stacks", %{conn: conn} do
      server = Factory.create!(:server)
      view = admin_view(conn, "/missions?new=1")

      assert has_element?(
               view,
               ~s(#{@form} input[name="mission[target_servers][]"][value="#{server.name}"])
             )

      assert has_element?(
               view,
               ~s(#{@form} select[name="mission[stack]"] option[value="phoenix"])
             )

      assert has_element?(
               view,
               ~s(#{@form} select[name="mission[stack]"] option[value="laravel"])
             )

      assert has_element?(view, ~s(#{@form} input[name="mission[branch]"][value="main"]))
    end

    test "without a server it says to add one first and cannot be sent", %{conn: conn} do
      view = admin_view(conn, "/missions?new=1")

      assert has_element?(view, "#mission-form-no-servers a[href^='https://']")
      assert has_element?(view, "#{@form} button[type=submit][disabled]")
    end

    test "adds the mission and opens its page", %{conn: conn} do
      server = Factory.create!(:server)
      view = admin_view(conn, "/missions?new=1")

      view |> form(@form, %{"mission" => params(server)}) |> render_submit()

      {path, flash} = assert_redirect(view)
      assert path == "/missions/shop"
      assert flash["info"] =~ "Shop"

      assert {:ok, project} = Project.by_slug("shop", authorize?: false)
      assert project.name == "Shop"
      assert project.repo == "git@github.com:example-org/shop.git"
      assert project.stack == :phoenix
      assert project.target_servers == [server.name]
      refute project.system
    end

    test "a refused mission stays on the form with what was typed and the reason", %{conn: conn} do
      server = Factory.create!(:server)
      Factory.create!(:project, %{slug: "shop"})
      view = admin_view(conn, "/missions?new=1")

      html =
        view
        |> form(@form, %{"mission" => params(server, %{"name" => "Second shop"})})
        |> render_submit()

      refute_redirected(view)
      assert has_element?(view, "#mission-form-error")
      assert has_element?(view, ~s(#{@form} input[name="mission[name]"][value="Second shop"]))
      refute html =~ "%Ash"
      assert {:ok, %{name: name}} = Project.by_slug("shop", authorize?: false)
      refute name == "Second shop"
    end

    test "no server ticked is refused with a sentence", %{conn: conn} do
      server = Factory.create!(:server)
      view = admin_view(conn, "/missions?new=1")

      render_submit(view, "create_mission", %{
        "mission" => Map.delete(params(server), "target_servers")
      })

      assert has_element?(view, "#mission-form-error", "server")
      assert {:ok, nil} = Project.by_slug("shop", authorize?: false, not_found_error?: false)
    end

    test "a user who is not an admin cannot send the event", %{conn: conn} do
      server = Factory.create!(:server)
      {:ok, view, _} = conn |> log_in_user_confirmed(create_user()) |> live("/missions")

      render_submit(view, "create_mission", %{"mission" => params(server)})

      assert {:ok, nil} = Project.by_slug("shop", authorize?: false, not_found_error?: false)
    end
  end
end
