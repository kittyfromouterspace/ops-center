defmodule OpsCenterWeb.NavigationTreeTest do
  @moduledoc """
  B-5397: the sidebar tree, the merged pages' redirects, and that every page
  without a path parameter can be reached from the sidebar.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory
  alias OpsCenterWeb.Nav

  defp data(overrides \\ %{}) do
    Map.merge(
      %{projects: [], statuses: %{}, approvals_count: 0, incidents_count: 0, addons: []},
      overrides
    )
  end

  defp tree(user, overrides \\ %{}) do
    for s <- Nav.sections(user, data(overrides)), s.id != :missions do
      {s.title, Enum.map(s.items, & &1.href)}
    end
  end

  describe "the tree" do
    test "an admin sees every section in order" do
      assert tree(%{platform_role: :admin}) == [
               {nil, ["/", "/activity", "/approvals", "/inbox", "/incidents", "/backlog", "/documents"]},
               {"Delivery", ["/deployments", "/drift", "/slo-attainment"]},
               {"Infrastructure",
                [
                  "/servers",
                  "/platform",
                  "/databases",
                  "/logs",
                  "/host-security",
                  "/secrets",
                  "/cost-allocation"
                ]},
               {"Admin", ["/audit", "/reboot-waves", "/users", "/settings"]},
               {"Personal", ["/notifications", "/security"]}
             ]
    end

    test "a user sees no admin-only entries" do
      tree = tree(%{platform_role: :user})
      hrefs = Enum.flat_map(tree, &elem(&1, 1))

      refute "/approvals" in hrefs
      refute "/audit" in hrefs
      refute "/reboot-waves" in hrefs
      # B-5398: Users and System settings are admin-only pages too.
      refute "/users" in hrefs
      refute "/settings" in hrefs
      refute Enum.any?(tree, &(elem(&1, 0) == "Admin"))
    end

    test "a mission user sees personal entries only" do
      assert tree(%{platform_role: :mission_user}) == [
               {nil, ["/inbox"]},
               {"Personal", ["/notifications", "/security"]}
             ]
    end

    test "the missions header links to the missions list" do
      missions = Enum.find(Nav.sections(%{platform_role: :admin}, data()), &(&1.id == :missions))
      assert missions.href == "/missions"
    end

    test "Incidents and Approvals carry their counts" do
      items =
        for s <-
              Nav.sections(
                %{platform_role: :admin},
                data(%{approvals_count: 2, incidents_count: 5})
              ),
            i <- s.items,
            into: %{},
            do: {i.href, i}

      assert items["/approvals"].badge == 2
      assert items["/incidents"].badge == 5
    end
  end

  describe "redirects" do
    setup %{conn: conn}, do: %{conn: log_in_user(conn, Factory.create!(:admin))}

    for {old, new} <- [
          {"/dashboard", "/alerts"},
          {"/atlas", "/servers?tab=services"},
          {"/vms", "/servers?tab=vms"},
          {"/build", "/deployments?tab=builds"},
          {"/backups", "/databases?tab=backups"},
          {"/log-analysis", "/logs?tab=findings"},
          {"/dispatch-audit", "/audit"}
        ] do
      test "#{old} goes to #{new}", %{conn: conn} do
        assert redirected_to(get(conn, unquote(old)), 301) == unquote(new)
      end
    end

    test "the query string is kept", %{conn: conn} do
      assert redirected_to(get(conn, "/dashboard?project=alpha"), 301) == "/alerts?project=alpha"
      assert redirected_to(get(conn, "/vms?q=web"), 301) == "/servers?tab=vms&q=web"
    end
  end

  describe "reachability" do
    # Pages that need a parameter are reached from their list page; these
    # are reached from a sidebar page or from Mission Control.
    @linked_from %{
      "/alerts" => "/",
      "/missions" => "/",
      "/campaigns" => "/backlog",
      # the user block under the sidebar, on every page
      "/sign-out" => "/"
    }

    test "every page without a path parameter is in the sidebar, a tab of a sidebar page, or linked from one",
         %{conn: conn} do
      conn = log_in_user(conn, Factory.create!(:admin))
      sidebar = for s <- Nav.sections(%{platform_role: :admin}, data()), i <- s.items, do: i.href

      routes =
        for %{path: path, plug: Phoenix.LiveView.Plug, verb: :get} <-
              Phoenix.Router.routes(OpsCenterWeb.Router),
            not String.contains?(path, ":"),
            not String.starts_with?(path, "/agents"),
            path not in ~w(/sign-in /register /reset /totp-verify /totp-setup /invite /forgot-password),
            uniq: true,
            do: path

      unreached =
        for path <- routes, path not in sidebar, reduce: [] do
          acc ->
            case Map.get(@linked_from, path) do
              nil ->
                ["#{path} (not in the sidebar, no page known to link to it)" | acc]

              from ->
                {:ok, _view, html} = live(conn, from)

                if html =~ ~s(href="#{path}"),
                  do: acc,
                  else: ["#{path} (#{from} does not link to it)" | acc]
            end
        end

      assert unreached == []
    end
  end
end
