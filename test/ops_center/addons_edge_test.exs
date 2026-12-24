defmodule OpsCenter.AddonsEdgeTest do
  @moduledoc """
  B-5061: the edge path map. An enabled, healthy add-on that names the project
  serving it gets one `paths.map` entry per core host: `<host><mount>/` →
  `be_<project>`. Nothing is produced while `:addon_edge_mounts` is off (the
  security review, B-5064, turns it on).
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Addons
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.HAProxyConfigSync

  @svc __MODULE__.Addon
  @keys [
    :coding_agent_url,
    :coding_agent_token,
    :coding_agent_edge_project,
    :addon_http_opts,
    :addon_edge_mounts,
    :addon_mount_hosts,
    :haproxy_static_edge
  ]

  setup do
    saved = for key <- @keys, do: {key, Application.fetch_env(:ops_center, key)}

    Application.delete_env(:ops_center, :coding_agent_url)
    Application.delete_env(:ops_center, :coding_agent_token)
    Application.delete_env(:ops_center, :coding_agent_edge_project)
    Application.put_env(:ops_center, :addon_http_opts, plug: {Req.Test, @svc})
    Application.put_env(:ops_center, :addon_edge_mounts, true)
    Application.delete_env(:ops_center, :haproxy_static_edge)

    Application.put_env(:ops_center, :addon_mount_hosts, ["Ops.Example.Test", "ops2.example.test"])

    on_exit(fn ->
      Addons.reset_cache()

      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:ops_center, key, v)
          :error -> Application.delete_env(:ops_center, key)
        end
      end
    end)

    Factory.create!(:project, %{slug: "agents_addon"})
    on_exit(fn -> HAProxyConfigSync.reset_edge_readiness() end)
    %{admin: Factory.create!(:admin)}
  end

  defp serve(mount \\ "/agents", status \\ 200) do
    Req.Test.stub(@svc, fn conn ->
      if status == 200 do
        Req.Test.json(conn, %{
          "slug" => "agents",
          "name" => "Agents",
          "version" => "1.0.0",
          "contract_version" => 1,
          "mount_path" => mount,
          "capabilities" => ["ui"],
          "nav" => []
        })
      else
        Plug.Conn.send_resp(conn, status, "down")
      end
    end)
  end

  defp add!(admin, attrs \\ %{}) do
    {:ok, addon} =
      Addons.create(
        Map.merge(
          %{
            slug: "agents",
            name: "Agents",
            base_url: "http://agents.test",
            token: "agents-core-token",
            enabled: true,
            edge_project: "agents_addon"
          },
          attrs
        ),
        admin
      )

    addon
  end

  test "a healthy mounted add-on gets one segment-exact entry per core host", %{admin: admin} do
    add!(admin)
    serve()
    :ok = Addons.refresh()

    assert Enum.sort(Addons.edge_entries()) == [
             {"ops.example.test/agents/", "be_agents_addon"},
             {"ops2.example.test/agents/", "be_agents_addon"}
           ]
  end

  test "nothing while edge mounts are switched off", %{admin: admin} do
    Application.put_env(:ops_center, :addon_edge_mounts, false)
    add!(admin)
    serve()
    :ok = Addons.refresh()

    assert Addons.edge_entries() == []
  end

  test "a disabled add-on loses its entry", %{admin: admin} do
    addon = add!(admin)
    serve()
    :ok = Addons.refresh()
    assert Addons.edge_entries() != []

    {:ok, _} = Addons.set_enabled(addon, false, admin)
    :ok = Addons.refresh()
    assert Addons.edge_entries() == []
  end

  test "an unhealthy add-on has no entry", %{admin: admin} do
    add!(admin)
    serve("/agents", 503)
    :ok = Addons.refresh()

    assert Addons.edge_entries() == []
  end

  test "an add-on that names no edge project has no entry", %{admin: admin} do
    add!(admin, %{edge_project: nil})
    serve()
    :ok = Addons.refresh()

    assert Addons.edge_entries() == []
  end

  test "a multi-segment mount, or one that shadows a core route, has no entry", %{admin: admin} do
    add!(admin)

    for mount <- ["/tools/agents", "/approvals", "/settings", "/api"] do
      serve(mount)
      :ok = Addons.refresh()
      assert Addons.edge_entries() == [], "#{mount} must not be mounted"
    end
  end

  test "edge_project must be a project slug", %{admin: admin} do
    assert {:error, _} =
             Addons.create(
               %{
                 slug: "agents",
                 name: "Agents",
                 base_url: "http://agents.test",
                 token: "t",
                 edge_project: "be_x space"
               },
               admin
             )
  end

  test "the environment entry mounts with CODING_AGENT_EDGE_PROJECT" do
    Application.put_env(:ops_center, :coding_agent_url, "http://agents.test")
    Application.put_env(:ops_center, :coding_agent_token, "service-token")
    Application.put_env(:ops_center, :coding_agent_edge_project, "agents_addon")
    serve()
    :ok = Addons.refresh()

    assert {"ops.example.test/agents/", "be_agents_addon"} in Addons.edge_entries()
  end

  test "the edge sync reconciles paths.map alongside the domain maps", %{admin: admin} do
    Application.put_env(:ops_center, :haproxy_static_edge, true)
    add!(admin)
    serve()
    :ok = Addons.refresh()

    maps = HAProxyConfigSync.desired_maps()

    assert {"/etc/haproxy/paths.map", paths} = List.keyfind(maps, "/etc/haproxy/paths.map", 0)
    assert {"ops.example.test/agents/", "be_agents_addon"} in paths
    assert List.keyfind(maps, "/etc/haproxy/domains.map", 0)
    assert List.keyfind(maps, "/etc/haproxy/domains-wildcard.map", 0)
  end

  # B-13: the file-model edge (no static edge) still syncs paths.map.
  describe "desired_maps/0 per edge mode" do
    # B-21: the cron deny map is synced on every edge model too.
    test "mounts on, file-model edge: paths.map (and the cron deny map), no domain maps", %{
      admin: admin
    } do
      add!(admin)
      serve()
      :ok = Addons.refresh()

      # B-26: and the live-stage map (no project here is live).
      assert [
               {"/etc/haproxy/paths.map", paths},
               {"/etc/haproxy/cron-deny.map", []},
               {"/etc/haproxy/stage-live.map", []}
             ] = HAProxyConfigSync.desired_maps()

      assert {"ops.example.test/agents/", "be_agents_addon"} in paths
    end

    test "mounts off, file-model edge: only the (empty) cron deny map" do
      Application.put_env(:ops_center, :addon_edge_mounts, false)

      assert HAProxyConfigSync.desired_maps() == [
               {"/etc/haproxy/cron-deny.map", []},
               {"/etc/haproxy/stage-live.map", []}
             ]
    end

    test "static edge without mounts: the domain maps and an empty paths.map" do
      Application.put_env(:ops_center, :addon_edge_mounts, false)
      Application.put_env(:ops_center, :haproxy_static_edge, true)
      maps = HAProxyConfigSync.desired_maps()
      assert List.keyfind(maps, "/etc/haproxy/domains.map", 0)
      assert {"/etc/haproxy/paths.map", []} = List.keyfind(maps, "/etc/haproxy/paths.map", 0)
    end
  end

  # B-13: links under a mount that does not route are dead; with mounts on,
  # an add-on gets sidebar links only while its mount is live.
  describe "nav_for/1 and the mount" do
    defp serve_nav(mount \\ "/agents") do
      Req.Test.stub(@svc, fn conn ->
        Req.Test.json(conn, %{
          "slug" => "agents",
          "name" => "Agents",
          "version" => "1.0.0",
          "contract_version" => 1,
          "mount_path" => mount,
          "capabilities" => ["ui"],
          "nav" => [%{"label" => "Overview", "path" => "/", "min_role" => "admin"}]
        })
      end)
    end

    test "a live mount shows the links", %{admin: admin} do
      add!(admin)
      serve_nav()
      :ok = Addons.refresh()

      assert [%{slug: "agents", items: [%{href: "/agents"}]}] = Addons.nav_for(admin)
      assert Addons.mount_status("agents") == {:mounted, "/agents"}
    end

    test "no edge project: no links, and the status says why", %{admin: admin} do
      add!(admin, %{edge_project: nil})
      serve_nav()
      :ok = Addons.refresh()

      assert Addons.nav_for(admin) == []
      assert Addons.mount_status("agents") == {:not_mounted, :no_edge_project}
    end

    test "a path core uses: no links", %{admin: admin} do
      add!(admin)
      serve_nav("/settings")
      :ok = Addons.refresh()

      assert Addons.nav_for(admin) == []
      assert Addons.mount_status("agents") == {:not_mounted, :path_taken}
    end

    test "a multi-segment path: no links", %{admin: admin} do
      add!(admin)
      serve_nav("/tools/agents")
      :ok = Addons.refresh()

      assert Addons.nav_for(admin) == []
      assert Addons.mount_status("agents") == {:not_mounted, :invalid_path}
    end

    test "not healthy", %{admin: admin} do
      add!(admin)
      serve("/agents", 503)
      :ok = Addons.refresh()

      assert Addons.mount_status("agents") == {:not_mounted, :not_healthy}
    end

    test "mounts off: the links stay (the operator routes the add-on another way)", %{
      admin: admin
    } do
      Application.put_env(:ops_center, :addon_edge_mounts, false)
      add!(admin, %{edge_project: nil})
      serve_nav()
      :ok = Addons.refresh()

      assert [%{slug: "agents"}] = Addons.nav_for(admin)
      assert Addons.mount_status("agents") == {:not_mounted, :mounts_off}
    end
  end

  describe "B-14: edge readiness and the edge project" do
    test "an edge without a writable paths.map: :edge_not_ready, entries unchanged", %{
      admin: admin
    } do
      add!(admin)
      serve()
      :ok = Addons.refresh()
      entries = Addons.edge_entries()

      HAProxyConfigSync.mark_edge_not_ready(
        "server1",
        HAProxyConfigSync.paths_map_file(),
        :eacces
      )

      assert Addons.mount_status("agents") == {:not_mounted, :edge_not_ready}
      assert Addons.edge_entries() == entries

      HAProxyConfigSync.mark_edge_ready("server1", HAProxyConfigSync.paths_map_file())
      assert Addons.mount_status("agents") == {:mounted, "/agents"}
    end

    test "create refuses an edge project that names no project", %{admin: admin} do
      assert {:error, message} =
               Addons.create(
                 %{
                   slug: "agents",
                   name: "Agents",
                   base_url: "http://agents.test",
                   edge_project: "ops-center-agent"
                 },
                 admin
               )

      assert message =~ "ops-center-agent"
    end

    test "a project that disappeared later: :unknown_project and no edge entry", %{admin: admin} do
      add!(admin)
      serve()

      OpsCenter.Domain.Project
      |> Ash.read!(authorize?: false)
      |> Enum.filter(&(&1.slug == "agents_addon"))
      |> Enum.each(&Ash.destroy!(&1, authorize?: false))

      :ok = Addons.refresh()

      assert Addons.mount_status("agents") == {:not_mounted, :unknown_project}
      assert Addons.edge_entries() == []
    end
  end
end
