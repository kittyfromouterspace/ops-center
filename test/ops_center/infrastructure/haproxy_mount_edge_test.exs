defmodule OpsCenter.Infrastructure.HAProxyMountEdgeTest do
  @moduledoc """
  B-5061: the edge's add-on path mounts, against a real HAProxy 2.8 (podman)
  running the rendered `haproxy-base.cfg.j2`, with two stub backends: core
  (`be_core`, routed by host) and an add-on (`be_addon`, mounted at /agents).

  Excluded by default (`:external_containers`); run with
  `mix test --only external_containers test/ops_center/infrastructure/haproxy_mount_edge_test.exs`.
  """
  use ExUnit.Case, async: false

  @moduletag :external_containers
  @moduletag timeout: 180_000

  @image "docker.io/library/haproxy:2.8"
  @host "ops.example.test"
  @role Path.expand("../../../infrastructure/roles/haproxy", __DIR__)

  # Renders the role's template with its defaults plus `overrides` (JSON).
  # Ansible's `bool` filter is the only non-Jinja filter it uses.
  @render ~S"""
  import json, sys, yaml, jinja2
  defaults, tmpl, out, overrides = sys.argv[1:5]
  env = jinja2.Environment(loader=jinja2.FileSystemLoader(tmpl.rsplit('/', 1)[0]))
  env.filters['bool'] = lambda v: v if isinstance(v, bool) else str(v).lower() in ('1', 'true', 'yes', 'on')
  vars = yaml.safe_load(open(defaults))
  vars.update(json.loads(overrides))
  open(out, 'w').write(env.get_template(tmpl.rsplit('/', 1)[1]).render(**vars))
  """

  defmodule Stub do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    def init(name), do: name

    # B-5064: `.../set-cookie/<variant>` answers with the Set-Cookie lines
    # below, so the edge's response rules can be tested.
    @cookies %{
      "own" => ["_agents_key=mine; Path=/agents; HttpOnly"],
      "core" => ["_ops_center_key=FIXED; Path=/; HttpOnly"],
      "both" => ["_agents_key=mine; Path=/agents", "_ops_center_key=FIXED; Path=/"],
      "case" => [" _OPS_CENTER_KEY=FIXED; Path=/"]
    }

    def call(%{path_info: path} = conn, name) do
      case Enum.take(path, -2) do
        ["set-cookie", variant] when is_map_key(@cookies, variant) ->
          conn
          |> Plug.Conn.prepend_resp_headers(Enum.map(@cookies[variant], &{"set-cookie", &1}))
          |> send_resp(200, name)

        _ ->
          route(conn, name)
      end
    end

    defp route(conn, name) do
      if String.ends_with?(conn.request_path, "/live/websocket") do
        conn
        |> WebSockAdapter.upgrade(OpsCenter.Infrastructure.HAProxyMountEdgeTest.Echo, [], [])
        |> halt()
      else
        body =
          Jason.encode!(%{
            backend: name,
            path: conn.request_path,
            # Every copy of a repeated header, so a spoofed one cannot hide.
            headers:
              conn.req_headers
              |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
              |> Map.new(fn {k, vs} -> {k, Enum.join(vs, ", ")} end)
          })

        conn |> put_resp_content_type("application/json") |> send_resp(200, body)
      end
    end
  end

  defmodule Echo do
    @moduledoc false
    @behaviour WebSock

    def init(s), do: {:ok, s}
    def handle_in({text, _}, s), do: {:push, {:text, text}, s}
    def handle_info(_, s), do: {:ok, s}
  end

  setup_all do
    if System.find_executable("podman") == nil or System.find_executable("python3") == nil,
      do: raise("needs podman and python3")

    dir = Path.join(System.tmp_dir!(), "b5061_edge_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "certs"))
    pem = Path.join([dir, "certs", "edge.pem"])

    {_, 0} =
      System.cmd(
        "openssl",
        [
          "req",
          "-x509",
          "-newkey",
          "rsa:2048",
          "-nodes",
          "-days",
          "1",
          "-subj",
          "/CN=#{@host}",
          "-keyout",
          pem <> ".key",
          "-out",
          pem <> ".crt"
        ],
        stderr_to_stdout: true
      )

    File.write!(pem, File.read!(pem <> ".crt") <> File.read!(pem <> ".key"))
    File.rm!(pem <> ".crt")
    File.rm!(pem <> ".key")
    File.write!(Path.join(dir, "cloudflare-ips.lst"), "")

    core = start_stub("core")
    addon = start_stub("addon")
    [http, https] = free_ports(2)

    File.write!(Path.join(dir, "domains.map"), "#{@host} be_core\n")
    File.write!(Path.join(dir, "domains-wildcard.map"), "")
    File.write!(Path.join(dir, "paths.map"), "#{@host}/agents/ be_addon\n")

    cfg =
      dir
      |> render(%{
        haproxy_static_edge: true,
        haproxy_paths_map: "/etc/haproxy/paths.map"
      })
      |> String.replace("bind *:80", "bind *:#{http}")
      |> String.replace("bind *:443", "bind *:#{https}")

    File.write!(
      Path.join(dir, "haproxy.cfg"),
      cfg <>
        """

        backend be_core
            server s1 127.0.0.1:#{core}

        backend be_addon
            server s1 127.0.0.1:#{addon}
        """
    )

    {out, code} =
      System.cmd(
        "podman",
        [
          "run",
          "--rm",
          "--user",
          "root",
          "-v",
          "#{dir}:/etc/haproxy:Z",
          @image,
          "haproxy",
          "-c",
          "-f",
          "/etc/haproxy/haproxy.cfg"
        ],
        stderr_to_stdout: true
      )

    if code != 0, do: raise("haproxy -c failed:\n" <> out)

    name = "b5061-edge-#{System.unique_integer([:positive])}"

    {_, 0} =
      System.cmd(
        "podman",
        [
          "run",
          "-d",
          "--rm",
          "--name",
          name,
          "--network",
          "host",
          "--user",
          "root",
          "-v",
          "#{dir}:/etc/haproxy:Z",
          @image,
          "haproxy",
          "-f",
          "/etc/haproxy/haproxy.cfg"
        ],
        stderr_to_stdout: true
      )

    on_exit(fn ->
      System.cmd("podman", ["rm", "-f", name], stderr_to_stdout: true)
      File.rm_rf!(dir)
    end)

    wait_for_port(https, name)
    %{dir: dir, https: https}
  end

  defp render(dir, overrides) do
    out = Path.join(dir, "rendered.cfg")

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
    # The container has no fusebox group; /dev/log is absent (logs dropped).
    out |> File.read!() |> String.replace(" group fusebox", "")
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

  describe "routing" do
    test "the mount wins over core's host route, segment-exact", ctx do
      assert %{"backend" => "addon", "path" => "/agents"} = served_by(ctx, "/agents")
      assert %{"backend" => "addon", "path" => "/agents/"} = served_by(ctx, "/agents/")

      assert %{"backend" => "addon", "path" => "/agents/runs/7"} =
               served_by(ctx, "/agents/runs/7?x=1")

      assert %{"backend" => "core"} = served_by(ctx, "/agentsx")
      assert %{"backend" => "core"} = served_by(ctx, "/approvals")
      assert %{"backend" => "core"} = served_by(ctx, "/")
    end

    test "machine paths under the mount never pass the edge", ctx do
      for path <- [
            "/agents/api",
            "/agents/api/v1/jobs",
            "/agents/mcp",
            "/agents/MCP/x",
            "/agents/dashboard/"
          ] do
        assert get(ctx, path).status == 404, path
      end

      assert %{"backend" => "addon"} = served_by(ctx, "/agents/apiary")
    end

    test "a WebSocket upgrade on the mount reaches the add-on", ctx do
      {:ok, s} =
        :ssl.connect(
          ~c"127.0.0.1",
          ctx.https,
          [verify: :verify_none, active: false, mode: :binary],
          5_000
        )

      :ok =
        :ssl.send(s, [
          "GET /agents/live/websocket HTTP/1.1\r\n",
          "Host: #{@host}\r\n",
          "Upgrade: websocket\r\nConnection: Upgrade\r\n",
          "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        ])

      {:ok, resp} = :ssl.recv(s, 0, 5_000)
      :ssl.close(s)
      assert resp =~ ~r{^HTTP/1\.1 101}
    end
  end

  describe "what the add-on receives" do
    test "never core's session cookie; its own cookies pass", ctx do
      for cookie <- [
            "_ops_center_key=CORE-SESSION; _agents_key=mine; other=1",
            "other=1; _ops_center_key=CORE-SESSION",
            "_agents_key=mine;_ops_center_key=CORE-SESSION;other=1"
          ] do
        %{"backend" => "addon", "headers" => h} =
          served_by(ctx, "/agents/x", [{"cookie", cookie}])

        refute (h["cookie"] || "") =~ "CORE-SESSION", cookie
        assert h["cookie"] =~ "other=1"
      end

      # Core itself still gets its cookie.
      %{"backend" => "core", "headers" => h} =
        served_by(ctx, "/settings", [{"cookie", "_ops_center_key=CORE-SESSION"}])

      assert h["cookie"] =~ "CORE-SESSION"
    end

    test "no client-sent forwarding or identity headers", ctx do
      %{"backend" => "addon", "headers" => h} =
        served_by(ctx, "/agents/x", [
          {"x-forwarded-for", "6.6.6.6"},
          {"x-forwarded-host", "evil.test"},
          {"x-forwarded-proto", "http"},
          {"x-forwarded-prefix", "/evil"},
          {"x-real-ip", "6.6.6.6"},
          {"x-remote-user", "admin@example.test"},
          {"x-auth-request-email", "admin@example.test"},
          {"x-ops-center-user", "admin"}
        ])

      refute h["x-forwarded-for"] =~ "6.6.6.6"
      assert h["x-forwarded-proto"] == "https"

      for k <-
            ~w(x-forwarded-host x-forwarded-prefix x-real-ip x-remote-user x-auth-request-email x-ops-center-user),
          do: refute(Map.has_key?(h, k), k)
    end
  end

  describe "what the browser receives from the add-on (B-5064)" do
    test "a response setting core's session cookie is refused", ctx do
      for variant <- ["core", "both", "case"] do
        resp = get(ctx, "/agents/set-cookie/#{variant}")
        assert resp.status == 502, variant
        refute Enum.any?(resp.headers["set-cookie"] || [], &(&1 =~ ~r/ops_center_key/i)), variant
      end
    end

    test "the add-on's own cookie passes", ctx do
      resp = get(ctx, "/agents/set-cookie/own")
      assert resp.status == 200
      assert [cookie] = resp.headers["set-cookie"]
      assert cookie =~ "_agents_key=mine"
    end

    test "core still sets its own session cookie", ctx do
      resp = get(ctx, "/set-cookie/core")
      assert resp.status == 200
      assert resp.body == "core"
      assert Enum.any?(resp.headers["set-cookie"], &(&1 =~ "_ops_center_key=FIXED"))
    end
  end

  describe "haproxy -c" do
    test "the template is valid with the static edge on and off", %{dir: dir} do
      for static <- [true, false] do
        File.write!(Path.join(dir, "check.cfg"), render(dir, %{haproxy_static_edge: static}))

        {out, code} =
          System.cmd(
            "podman",
            [
              "run",
              "--rm",
              "--user",
              "root",
              "-v",
              "#{dir}:/etc/haproxy:Z",
              @image,
              "haproxy",
              "-c",
              "-f",
              "/etc/haproxy/check.cfg"
            ],
            stderr_to_stdout: true
          )

        assert code == 0, "static_edge=#{static}:\n" <> out
      end
    end
  end
end
