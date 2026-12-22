defmodule OpsCenter.Infrastructure.HAProxyMountFileEdgeRoutingTest do
  @moduledoc """
  B-13: add-on path mounts on the FILE-MODEL edge against a real HAProxy 2.8
  (podman). The base config is rendered with `haproxy_static_edge` off and
  `haproxy_addon_mounts` on; core is routed by a host ACL appended after the
  base, as `Fusebox.HAProxy.assemble_config/2` does.

  Excluded by default (`:external_containers`); run with
  `mix test --only external_containers test/ops_center/infrastructure/haproxy_mount_file_edge_routing_test.exs`.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Infrastructure.HAProxyMountEdgeTest.Stub

  @moduletag :external_containers
  @moduletag timeout: 180_000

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

  setup_all do
    if System.find_executable("podman") == nil, do: raise("needs podman")

    dir = Path.join(System.tmp_dir!(), "b13_file_edge_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "certs"))
    pem = Path.join([dir, "certs", "edge.pem"])

    {_, 0} =
      System.cmd(
        "openssl",
        ~w(req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=#{@host}) ++
          ["-keyout", pem <> ".key", "-out", pem <> ".crt"],
        stderr_to_stdout: true
      )

    File.write!(pem, File.read!(pem <> ".crt") <> File.read!(pem <> ".key"))
    File.rm!(pem <> ".crt")
    File.rm!(pem <> ".key")
    File.write!(Path.join(dir, "cloudflare-ips.lst"), "")
    File.write!(Path.join(dir, "paths.map"), "#{@host}/agents/ be_addon\n")

    core = start_stub("core")
    addon = start_stub("addon")
    [http, https] = free_ports(2)

    base =
      dir
      |> render(%{haproxy_static_edge: false, haproxy_addon_mounts: true})
      |> String.replace("bind *:80", "bind *:#{http}")
      |> String.replace("bind *:443", "bind *:#{https}")

    # What Fusebox.HAProxy.assemble_config/2 appends on the file-model edge:
    # the host ACL routes after the base config, then the backends.
    cfg =
      String.trim_trailing(base) <>
        """


            # -- Service routing (managed by Fusebox) --
            acl host_be_core hdr(host) -i #{@host}
            use_backend be_core if host_be_core

        backend be_core
            server s1 127.0.0.1:#{core}

        backend be_addon
            server s1 127.0.0.1:#{addon}
        """

    File.write!(Path.join(dir, "haproxy.cfg"), cfg)

    {out, code} = podman(dir, ["haproxy", "-c", "-f", "/etc/haproxy/haproxy.cfg"])
    if code != 0, do: raise("haproxy -c failed:\n" <> out)

    name = "b13-file-edge-#{System.unique_integer([:positive])}"

    {_, 0} =
      System.cmd(
        "podman",
        ~w(run -d --rm --name #{name} --network host --user root -v #{dir}:/etc/haproxy:Z) ++
          [@image, "haproxy", "-f", "/etc/haproxy/haproxy.cfg"],
        stderr_to_stdout: true
      )

    on_exit(fn ->
      System.cmd("podman", ["rm", "-f", name], stderr_to_stdout: true)
      File.rm_rf!(dir)
    end)

    wait_for_port(https, name)
    %{https: https}
  end

  test "the mount wins over core's host route, segment-exact", ctx do
    assert %{"backend" => "addon", "path" => "/agents"} = served_by(ctx, "/agents")
    assert %{"backend" => "addon", "path" => "/agents/runs"} = served_by(ctx, "/agents/runs")
    assert %{"backend" => "core"} = served_by(ctx, "/agentsx")
    assert %{"backend" => "core"} = served_by(ctx, "/")
  end

  test "machine paths under the mount never pass", ctx do
    for path <- ["/agents/api", "/agents/mcp", "/agents/dashboard/"] do
      assert get(ctx, path).status == 404, path
    end
  end

  test "core's session cookie never reaches the add-on", ctx do
    %{"headers" => headers} =
      served_by(ctx, "/agents", [{"cookie", "_ops_center_key=SECRET; _agents_key=mine"}])

    refute headers["cookie"] =~ "_ops_center_key"
    assert headers["cookie"] =~ "_agents_key=mine"
  end

  test "an add-on response that sets core's cookie is refused", ctx do
    assert get(ctx, "/agents/set-cookie/core").status == 502
  end

  defp podman(dir, args) do
    System.cmd(
      "podman",
      ["run", "--rm", "--user", "root", "-v", "#{dir}:/etc/haproxy:Z", @image | args],
      stderr_to_stdout: true
    )
  end

  defp start_stub(name) do
    {:ok, pid} =
      Bandit.start_link(plug: {Stub, name}, ip: {127, 0, 0, 1}, port: 0, startup_log: false)

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    port
  end

  defp free_ports(n) do
    socks = for _ <- 1..n, do: elem(:gen_tcp.listen(0, ip: {127, 0, 0, 1}), 1)
    ports = Enum.map(socks, &elem(:inet.port(&1), 1))
    Enum.each(socks, &:gen_tcp.close/1)
    ports
  end

  defp wait_for_port(port, name, tries \\ 100) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [], 200) do
      {:ok, s} ->
        :gen_tcp.close(s)

      _ when tries > 0 ->
        Process.sleep(100)
        wait_for_port(port, name, tries - 1)

      _ ->
        {logs, _} = System.cmd("podman", ["logs", name], stderr_to_stdout: true)
        flunk("haproxy did not come up:\n" <> logs)
    end
  end

  defp get(ctx, path, headers \\ []) do
    Req.get!("https://127.0.0.1:#{ctx.https}#{path}",
      headers: [{"host", @host} | headers],
      connect_options: [transport_opts: [verify: :verify_none]],
      retry: false,
      decode_body: false
    )
  end

  defp served_by(ctx, path, headers \\ []) do
    resp = get(ctx, path, headers)
    if resp.status == 200, do: Jason.decode!(resp.body), else: resp.status
  end
end
