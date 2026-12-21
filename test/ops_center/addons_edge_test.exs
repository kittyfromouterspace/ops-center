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
    :addon_mount_hosts
  ]

  setup do
    saved = for key <- @keys, do: {key, Application.fetch_env(:ops_center, key)}

    Application.delete_env(:ops_center, :coding_agent_url)
    Application.delete_env(:ops_center, :coding_agent_token)
    Application.delete_env(:ops_center, :coding_agent_edge_project)
    Application.put_env(:ops_center, :addon_http_opts, plug: {Req.Test, @svc})
    Application.put_env(:ops_center, :addon_edge_mounts, true)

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
    add!(admin)
    serve()
    :ok = Addons.refresh()

    maps = HAProxyConfigSync.desired_maps()

    assert {"/etc/haproxy/paths.map", paths} = List.keyfind(maps, "/etc/haproxy/paths.map", 0)
    assert {"ops.example.test/agents/", "be_agents_addon"} in paths
    assert List.keyfind(maps, "/etc/haproxy/domains.map", 0)
    assert List.keyfind(maps, "/etc/haproxy/domains-wildcard.map", 0)
  end
end
