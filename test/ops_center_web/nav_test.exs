defmodule OpsCenterWeb.NavTest do
  @moduledoc """
  B-5063: one sidebar, as data. `OpsCenterWeb.Nav` builds the role-filtered
  sections, core's layout renders them, and `GET /nav` serves the same data
  as JSON to the signed-in browser, so an add-on page mounted under ops
  center's origin (Agents at /agents) can show ops center's sidebar.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory
  alias OpsCenterWeb.Nav

  defp hrefs(sections), do: for(s <- sections, i <- s.items, do: i.href)

  defp data(overrides \\ %{}) do
    Map.merge(%{projects: [], statuses: %{}, approvals_count: 0, addons: []}, overrides)
  end

  describe "sections/2" do
    test "an admin sees every core entry, the approvals badge and add-on sections" do
      admin = %{platform_role: :admin}

      addon = %{
        slug: "agents",
        name: "Agents",
        items: [%{label: "Overview", href: "/agents", icon: "hero-cpu-chip"}]
      }

      sections = Nav.sections(admin, data(%{approvals_count: 3, addons: [addon]}))

      assert "/" in hrefs(sections)
      assert "/settings" in hrefs(sections)
      assert "/agents" in hrefs(sections)

      approvals = for s <- sections, i <- s.items, i.href == "/approvals", do: i
      assert [%{badge: 3}] = approvals

      assert %{title: "Agents", addon: "agents"} = Enum.find(sections, &(&1[:addon] == "agents"))
    end

    test "a mission user sees missions and personal entries only" do
      project = %{id: "p1", slug: "alpha", name: "Alpha"}
      sections = Nav.sections(%{platform_role: :mission_user}, data(%{projects: [project]}))

      assert hrefs(sections) == ["/inbox", "/missions/alpha", "/notifications", "/security"]
    end

    test "a plain user sees no admin-only entries" do
      hrefs = hrefs(Nav.sections(%{platform_role: :user}, data()))

      # B-5398: System settings is admin-only.
      refute "/settings" in hrefs
      refute "/approvals" in hrefs
      refute "/audit" in hrefs
    end
  end

  describe "GET /nav" do
    test "signed out: 401 JSON, no sidebar", %{conn: conn} do
      conn = get(conn, "/nav")
      assert conn.status == 401
      assert json_response(conn, 401)["error"]
    end

    test "an admin gets the sidebar as JSON, uncached", %{conn: conn} do
      admin = Factory.create!(:admin)

      conn =
        conn |> log_in_user(admin) |> put_req_header("accept", "application/json") |> get("/nav")

      body = json_response(conn, 200)
      assert get_resp_header(conn, "cache-control") == ["no-store"]

      items = for s <- body["sections"], i <- s["items"], do: i

      assert %{"label" => "Mission Control", "href" => "/", "icon" => "hero-command-line"} =
               Enum.find(items, &(&1["href"] == "/"))

      assert Enum.any?(items, &(&1["href"] == "/approvals"))
      assert Enum.all?(items, &String.starts_with?(&1["href"], "/"))
    end

    test "a mission user's JSON has no admin entries", %{conn: conn} do
      user =
        :user
        |> Factory.create!()
        |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
        |> Ash.update!()

      conn = conn |> log_in_user(user) |> get("/nav")

      hrefs = for s <- json_response(conn, 200)["sections"], i <- s["items"], do: i["href"]
      refute "/settings" in hrefs
      assert "/security" in hrefs
    end
  end

  test "a mission user's JSON lists only their own missions", %{conn: conn} do
    mine = Factory.create!(:project, %{name: "Nav Mine", slug: "nav-mine"})
    _other = Factory.create!(:project, %{name: "Nav Other", slug: "nav-other"})

    user =
      :user
      |> Factory.create!()
      |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
      |> Ash.update!()

    OpsCenter.Domain.ProjectMembership.add_member!(
      %{project_id: mine.id, user_id: user.id, role: :viewer},
      authorize?: false
    )

    hrefs =
      for s <-
            conn
            |> log_in_user(user)
            |> get("/nav")
            |> json_response(200)
            |> Access.get("sections"),
          i <- s["items"],
          do: i["href"]

    assert "/missions/nav-mine" in hrefs
    refute "/missions/nav-other" in hrefs
  end

  test "core's own sidebar renders exactly the JSON's links", %{conn: conn} do
    admin = Factory.create!(:admin)
    conn = log_in_user(conn, admin)

    json_hrefs =
      for s <- json_response(get(conn, "/nav"), 200)["sections"], i <- s["items"], do: i["href"]

    {:ok, view, _html} = live(conn, ~p"/")

    for href <- json_hrefs do
      assert has_element?(view, ~s(#ops-shell nav a[href="#{href}"])) or
               has_element?(view, ~s(#ops-shell a[href="#{href}"])),
             "sidebar lacks #{href}"
    end
  end
end
