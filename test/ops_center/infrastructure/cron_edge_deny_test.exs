defmodule OpsCenter.Infrastructure.CronEdgeDenyTest do
  @moduledoc """
  B-21 slice 3: the public edge refuses declared kind-A cron paths unless the
  cron is `public: true` (owner decision 2026-12-23). The control plane keeps
  `/etc/haproxy/cron-deny.map` (`<host><path>/ cron:<slug>/<name>`) current on
  every edge over the stats socket. `ft_https` denies (404) any request whose
  normalised `<host><path>/` starts with a key. The control plane's own runner
  reaches replicas directly, never through the edge.
  """
  use OpsCenter.DataCase, async: false

  import OpsCenter.CronFixtures

  alias OpsCenter.Infrastructure.HAProxyConfigSync, as: Sync

  @template Path.expand(
              "../../../infrastructure/roles/haproxy/templates/haproxy-base.cfg.j2",
              __DIR__
            )
  @defaults Path.expand("../../../infrastructure/roles/haproxy/defaults/main.yml", __DIR__)
  @tasks Path.expand("../../../infrastructure/roles/haproxy/tasks/main.yml", __DIR__)

  describe "cron_deny_key/2 (pure)" do
    test "host + path, lowercased, with one trailing slash" do
      assert Sync.cron_deny_key("App.Example.test", "/api/cron/Cleanup") ==
               "app.example.test/api/cron/cleanup/"

      assert Sync.cron_deny_key("app.example.test", "/api/cron/x/") ==
               "app.example.test/api/cron/x/"
    end

    test "normalised like the edge normalises the request: decoded, merged slashes, no ./ segments" do
      assert Sync.cron_deny_key("a.test", "//api//cron/./x") == "a.test/api/cron/x/"
      assert Sync.cron_deny_key("a.test", "/api/cron/%78") == "a.test/api/cron/x/"
    end

    test "nothing for a missing or wildcard domain, or for characters the socket must never see" do
      assert Sync.cron_deny_key(nil, "/x") == nil
      assert Sync.cron_deny_key("*.a.test", "/x") == nil
      assert Sync.cron_deny_key("a.test", "/x y") == nil
      assert Sync.cron_deny_key("a.test", "/x\nadd map /etc/haproxy/domains.map evil be_x") == nil
      assert Sync.cron_deny_key("a b.test", "/x") == nil
    end
  end

  describe "cron_deny_pairs/0" do
    test "every domain of the project, for each non-public cron", %{} do
      p =
        project!(%{
          domain: "shop.example.test",
          domains: ["www.shop.example.test", "*.shop.example.test"]
        })

      cron!(p, %{name: "cleanup", path: "/api/cron/cleanup"})
      cron!(p, %{name: "open", path: "/api/cron/open", public: true})
      cron!(p, %{name: "held", path: "/api/cron/held", paused: true})

      pairs = Map.new(Sync.cron_deny_pairs())

      assert pairs["shop.example.test/api/cron/cleanup/"] == "cron:#{p.slug}/cleanup"
      assert pairs["www.shop.example.test/api/cron/cleanup/"] == "cron:#{p.slug}/cleanup"
      # paused does not make a path public
      assert pairs["shop.example.test/api/cron/held/"]
      refute Enum.any?(Map.keys(pairs), &String.contains?(&1, "/api/cron/open"))
      refute Enum.any?(Map.keys(pairs), &String.starts_with?(&1, "*"))
    end
  end

  test "desired_maps carries the cron map on both edge models" do
    p = project!(%{domain: "shop.example.test"})
    cron!(p, %{name: "j", path: "/api/cron/j"})

    for static <- [false, true] do
      Application.put_env(:ops_center, :haproxy_static_edge, static)

      try do
        assert {_, [{"shop.example.test/api/cron/j/", _}]} =
                 List.keyfind(Sync.desired_maps(), "/etc/haproxy/cron-deny.map", 0)
      after
        Application.delete_env(:ops_center, :haproxy_static_edge)
      end
    end
  end

  describe "edge_status/2 (pure)" do
    test "in sync, drifted (missing/extra) or unreachable" do
      want = [{"a.test/x/", "cron:p/x"}]
      assert Sync.edge_status(want, {:ok, %{"a.test/x/" => "cron:p/x"}}) == :in_sync

      assert Sync.edge_status(want, {:ok, %{"b.test/y/" => "cron:p/y"}}) ==
               {:drift, ["a.test/x/"], ["b.test/y/"]}

      assert Sync.edge_status(want, {:badrpc, :nodedown}) == :unreachable
      assert Sync.edge_status(want, {:error, :no_such_map}) == :unreachable
    end
  end

  describe "the edge template" do
    setup do
      %{tmpl: File.read!(@template)}
    end

    test "ft_https denies with 404 on a normalised host+path prefix match, raw or decoded", %{
      tmpl: tmpl
    } do
      norm =
        "lower,regsub(:[0-9]+/,/),regsub($,/),regsub(/+,/,g),regsub(/[.]/,/,g),map_beg({{ haproxy_cron_deny_map }}) -m found"

      assert tmpl =~ "acl cron_path_raw base," <> norm
      assert tmpl =~ "acl cron_path_dec base,url_dec," <> norm
      assert tmpl =~ "http-request deny deny_status 404 if cron_path_raw || cron_path_dec"
    end

    test "the rule is on both edge models and runs before any backend is chosen", %{tmpl: tmpl} do
      {rule, _} = :binary.match(tmpl, "map_beg({{ haproxy_cron_deny_map }})")

      {static_block, _} =
        :binary.match(
          tmpl,
          "{% if (haproxy_static_edge | default(false) | bool) or (haproxy_addon_mounts"
        )

      {https, _} = :binary.match(tmpl, "frontend ft_https")
      {route, _} = :binary.match(tmpl, "use_backend %[var(txn.tenant_be)]")
      assert https < rule and rule < static_block and rule < route
    end

    test "on by default; the map file is seeded on every edge without clobbering it" do
      assert File.read!(@defaults) =~ ~r/^haproxy_cron_deny: true$/m
      assert File.read!(@defaults) =~ ~r|^haproxy_cron_deny_map: /etc/haproxy/cron-deny.map$|m
      tasks = File.read!(@tasks)
      assert tasks =~ "dest: \"{{ haproxy_cron_deny_map }}\""
      [task] = Regex.run(~r/- name: Deploy the cron deny map.*?\n\n/s, tasks)
      assert task =~ "force: false"
      refute task =~ "haproxy_static_edge"
    end
  end
end
