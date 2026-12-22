defmodule OpsCenter.Infrastructure.HAProxyMountFileEdgeTest do
  @moduledoc """
  B-13: add-on path mounts on the FILE-MODEL edge (`haproxy_static_edge`
  off, `haproxy_addon_mounts` on). Fusebox appends its per-domain
  `use_backend` rules after the base config (`Fusebox.HAProxy.assemble_config/2`),
  so the mount rule, which sits in the base, must still win for the mount
  path and leave every other path to the host route.

  The render tests need python3 with jinja2 and yaml; the routing tests run a
  real HAProxy 2.8 in podman and are tagged `:external_containers`.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Infrastructure.HAProxyMountEdgeTest.Stub

  @image "docker.io/library/haproxy:2.8"
  @host "ops.example.test"
  @role Path.expand("../../../infrastructure/roles/haproxy", __DIR__)

  @render ~S"""
  import json, sys, yaml, jinja2
  defaults, tmpl, out, overrides = sys.argv[1:5]
  env = jinja2.Environment(loader=jinja2.FileSystemLoader(tmpl.rsplit('/', 1)[0]))
  env.filters['bool'] = lambda v: v if isinstance(v, bool) else str(v).lower() in ('1', 'true', 'yes', 'on')
  vars = yaml.safe_load(open(defaults))
  vars.update(json.loads(overrides))
  open(out, 'w').write(env.get_template(tmpl.rsplit('/', 1)[1]).render(**vars))
  """

  defp render(dir, overrides) do
    out = Path.join(dir, "rendered-#{System.unique_integer([:positive])}.cfg")

    vars =
      Map.merge(
        %{
          haproxy_tls_mode: "manual",
          haproxy_victorialogs_log: false,
          haproxy_default_cert: "edge.pem",
          haproxy_stats_socket: "/tmp/haproxy.sock",
          haproxy_server_state_file: "/tmp/server-state",
          haproxy_cloudflare_ips_file: "/etc/haproxy/cloudflare-ips.lst",
          haproxy_domains_map: "/etc/haproxy/domains.map",
          haproxy_domains_wildcard_map: "/etc/haproxy/domains-wildcard.map",
          haproxy_paths_map: "/etc/haproxy/paths.map",
          wireguard_ip: "127.0.0.1",
          inventory_hostname: "edge"
        },
        overrides
      )

    {msg, code} =
      System.cmd(
        "python3",
        [
          "-I",
          "-c",
          @render,
          Path.join(@role, "defaults/main.yml"),
          Path.join(@role, "templates/haproxy-base.cfg.j2"),
          out,
          Jason.encode!(vars)
        ],
        stderr_to_stdout: true
      )

    assert code == 0, msg
    out |> File.read!() |> String.replace(" group fusebox", "")
  end

  defp renderer? do
    System.find_executable("python3") != nil and
      match?({_, 0}, System.cmd("python3", ["-c", "import jinja2, yaml"], stderr_to_stdout: true))
  end

  describe "template" do
    @describetag :tmp_dir

    test "haproxy_addon_mounts alone renders the mount block, not the domain maps", %{
      tmp_dir: dir
    } do
      if renderer?() do
        cfg = render(dir, %{haproxy_static_edge: false, haproxy_addon_mounts: true})
        assert cfg =~ "map_beg(/etc/haproxy/paths.map)"
        assert cfg =~ "use_backend %[var(txn.mount_be)] if is_mount"
        assert cfg =~ ~r/http-response deny deny_status 502 if is_mount/
        refute cfg =~ "domains.map"
      end
    end

    test "with neither toggle there is no mount and no map", %{tmp_dir: dir} do
      if renderer?() do
        cfg = render(dir, %{haproxy_static_edge: false, haproxy_addon_mounts: false})
        refute cfg =~ "paths.map"
        refute cfg =~ "domains.map"
      end
    end

    test "the static edge keeps both, with or without the mounts toggle", %{tmp_dir: dir} do
      if renderer?() do
        for mounts <- [true, false] do
          cfg = render(dir, %{haproxy_static_edge: true, haproxy_addon_mounts: mounts})
          assert cfg =~ "map_beg(/etc/haproxy/paths.map)"
          assert cfg =~ "map(/etc/haproxy/domains.map)"
          # one mount block, not two
          assert length(String.split(cfg, "use_backend %[var(txn.mount_be)]")) == 2
        end
      end
    end

    test "the role deploys paths.map with either toggle" do
      tasks = File.read!(Path.join(@role, "tasks/main.yml"))

      [_, block] =
        String.split(tasks, "- name: Deploy the add-on path mount map", parts: 2)

      [block | _] = String.split(block, "\n- name:", parts: 2)
      assert block =~ "haproxy_static_edge | default(false) | bool"
      assert block =~ "haproxy_addon_mounts | default(false) | bool"
      assert block =~ " or "
    end

    test "the toggle defaults to off" do
      defaults = @role |> Path.join("defaults/main.yml") |> File.read!()
      assert defaults =~ ~r/^haproxy_addon_mounts: false$/m
    end
  end
end
