defmodule OpsCenterWeb.AddonsSettingsTest do
  @moduledoc """
  B-5059: Settings → Add-ons manages the registry, and a healthy add-on with
  a UI gets its own sidebar section.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Addons
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.HAProxyConfigSync

  @svc __MODULE__.Addon

  setup do
    saved =
      for key <- [:coding_agent_url, :coding_agent_token, :addon_http_opts, :addon_edge_mounts],
          do: {key, Application.fetch_env(:ops_center, key)}

    Application.delete_env(:ops_center, :coding_agent_url)
    # B-14: an add-on's edge project must be a project here.
    Factory.create!(:project, %{slug: "agents_addon"})
    on_exit(fn -> HAProxyConfigSync.reset_edge_readiness() end)
    Req.Test.set_req_test_to_shared()
    Application.put_env(:ops_center, :addon_http_opts, plug: {Req.Test, @svc})

    Req.Test.stub(@svc, fn conn ->
      Req.Test.json(conn, %{
        "slug" => "agents",
        "name" => "Agents",
        "version" => "1.2.0",
        "contract_version" => 1,
        "mount_path" => "/agents",
        "capabilities" => ["ui"],
        "nav" => [%{"label" => "Executions", "path" => "/runs", "min_role" => "admin"}]
      })
    end)

    on_exit(fn ->
      Req.Test.set_req_test_to_private()
      Addons.reset_cache()

      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:ops_center, key, v)
          :error -> Application.delete_env(:ops_center, key)
        end
      end
    end)

    %{admin: Factory.create!(:admin)}
  end

  defp open_tab(conn, admin) do
    # B-5401: add-ons are on the landing tab (Integrations).
    {:ok, view, _} = conn |> log_in_user_confirmed(admin) |> live(~p"/settings")
    view
  end

  test "an admin adds an add-on; it is checked and the token never shows", %{
    conn: conn,
    admin: admin
  } do
    view = open_tab(conn, admin)
    assert has_element?(view, "#addons-empty")

    view
    |> form("#addon-form", %{
      addon: %{
        slug: "agents",
        name: "Agents",
        base_url: "http://agents.test",
        token: "very-secret-core-token",
        edge_project: "agents_addon"
      }
    })
    |> render_submit()

    html = render(view)
    assert has_element?(view, "#addon-agents", "http://agents.test")
    # B-5061: the project whose edge backend serves the mount.
    assert has_element?(view, "#addon-agents", "be_agents_addon")
    assert [%{edge_project: "agents_addon"}] = Addons.all()
    assert has_element?(view, "#addon-agents", "Healthy")
    assert has_element?(view, "#addon-agents", "1.2.0")
    refute html =~ "very-secret-core-token"
  end

  test "disable, check now and delete", %{conn: conn, admin: admin} do
    {:ok, addon} =
      Addons.create(
        %{
          slug: "agents",
          name: "Agents",
          base_url: "http://agents.test",
          token: "t",
          enabled: true
        },
        admin
      )

    view = open_tab(conn, admin)

    view |> element("#addon-agents button", "Check now") |> render_click()
    assert has_element?(view, "#addon-agents", "Healthy")

    view |> element("#addon-agents button", "Disable") |> render_click()
    assert has_element?(view, "#addon-agents", "Disabled")
    refute Ash.get!(OpsCenter.Domain.Addon, addon.id, authorize?: false).enabled

    view |> element("#addon-agents button", "Delete") |> render_click()
    refute has_element?(view, "#addon-agents")
  end

  test "the environment entry is shown read-only", %{conn: conn, admin: admin} do
    Application.put_env(:ops_center, :coding_agent_url, "http://env-agents.test")
    view = open_tab(conn, admin)

    assert has_element?(view, "#addon-agents", "CODING_AGENT_URL")
    refute has_element?(view, "#addon-agents button", "Delete")
  end

  test "a healthy add-on gets a sidebar section with prefixed links", %{
    conn: conn,
    admin: admin
  } do
    {:ok, _} =
      Addons.create(
        %{
          slug: "agents",
          name: "Agents",
          base_url: "http://agents.test",
          token: "t",
          enabled: true
        },
        admin
      )

    :ok = Addons.refresh()

    {:ok, view, _} = conn |> log_in_user(admin) |> live(~p"/audit")
    assert has_element?(view, "#nav-addon-agents", "Agents")
    assert has_element?(view, ~s(#nav-addon-agents a[href="/agents/runs"]), "Executions")
  end

  # B-13: the row says where the add-on is mounted, or why its links are not
  # served.
  describe "mount status" do
    defp register!(admin, edge_project) do
      {:ok, _} =
        Addons.create(
          %{
            slug: "agents",
            name: "Agents",
            base_url: "http://agents.test",
            token: "t",
            edge_project: edge_project
          },
          admin
        )

      :ok = Addons.refresh()
    end

    test "mounted", %{conn: conn, admin: admin} do
      Application.put_env(:ops_center, :addon_edge_mounts, true)
      register!(admin, "agents_addon")
      view = open_tab(conn, admin)
      assert has_element?(view, "#addon-agents-mount", "Mounted at /agents")
    end

    test "B-14: an edge without paths.map says what to run", %{conn: conn, admin: admin} do
      Application.put_env(:ops_center, :addon_edge_mounts, true)
      register!(admin, "agents_addon")

      HAProxyConfigSync.mark_edge_not_ready(
        "server1",
        HAProxyConfigSync.paths_map_file(),
        :eacces
      )

      view = open_tab(conn, admin)
      assert has_element?(view, "#addon-agents-mount", "haproxy_addon_mounts")
    end

    test "B-14: the edge project is picked from existing projects", %{conn: conn, admin: admin} do
      view = open_tab(conn, admin)

      # B-5401: a form of its own under the list, not in a card header.
      assert has_element?(view, "#addon-register > form#addon-form")
      refute has_element?(view, ".cyber-card #addon-form")

      assert has_element?(
               view,
               ~s(#addon-form select[name="addon[edge_project]"] option[value="agents_addon"])
             )
    end

    test "no edge project", %{conn: conn, admin: admin} do
      Application.put_env(:ops_center, :addon_edge_mounts, true)
      register!(admin, nil)
      view = open_tab(conn, admin)
      assert has_element?(view, "#addon-agents-mount", "Not mounted: no edge mission")
    end

    test "mounts off", %{conn: conn, admin: admin} do
      Application.put_env(:ops_center, :addon_edge_mounts, false)
      register!(admin, "agents_addon")
      view = open_tab(conn, admin)
      assert has_element?(view, "#addon-agents-mount", "Edge mounts are off")
    end
  end
end
