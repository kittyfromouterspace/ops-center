defmodule OpsCenter.Infrastructure.HAProxyCronDenyEdgeTest do
  @moduledoc """
  B-21: the public edge refuses declared cron paths, against a real HAProxy
  2.8 (podman) running the rendered `haproxy-base.cfg.j2` with a cron deny
  map. Each request either reaches the stub backend (200) or is refused (404).

  Excluded by default (`:external_containers`); run with
  `mix test --only external_containers test/ops_center/infrastructure/haproxy_cron_deny_edge_test.exs`.
  """
  use ExUnit.Case, async: false

  @moduletag :external_containers
  @moduletag timeout: 180_000

  @image "docker.io/library/haproxy:2.8"
  @host "app.example.test"
  @other "other.example.test"
  @test_host "test.example.test"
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
    def call(conn, name), do: send_resp(conn, 200, name <> " " <> conn.request_path)
  end

  setup_all do
    if System.find_executable("podman") == nil or System.find_executable("python3") == nil,
      do: raise("needs podman and python3")

    dir = Path.join(System.tmp_dir!(), "b21_edge_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "certs"))
    pem = Path.join([dir, "certs", "edge.pem"])

    {_, 0} =
      System.cmd(
        "openssl",
        ~w(req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=#{@host} -keyout #{pem}.key -out #{pem}.crt),
        stderr_to_stdout: true
      )

    File.write!(pem, File.read!(pem <> ".crt") <> File.read!(pem <> ".key"))
    File.rm!(pem <> ".crt")
    File.rm!(pem <> ".key")
    File.write!(Path.join(dir, "cloudflare-ips.lst"), "")

    core = start_stub("core")
    [http, https] = free_ports(2)

    test_site = start_stub("test_site")

    File.write!(
      Path.join(dir, "domains.map"),
      "#{@host} be_core\n#{@other} be_core\n#{@test_host} be_test_site\n"
    )

    # B-26: be_core is live; be_test_site is not in the map, so it is a test site.
    File.write!(Path.join(dir, "stage-live.map"), "be_core live\n")
    File.write!(Path.join(dir, "domains-wildcard.map"), "")
    File.write!(Path.join(dir, "paths.map"), "")

    # The key exactly as the control plane computes it.
    key = OpsCenter.Infrastructure.HAProxyConfigSync.cron_deny_key(@host, "/api/cron/job")
    File.write!(Path.join(dir, "cron-deny.map"), "#{key} cron:app/job\n")

    cfg =
      dir
      |> render(%{
        haproxy_static_edge: true,
        haproxy_paths_map: "/etc/haproxy/paths.map",
        haproxy_cron_deny_map: "/etc/haproxy/cron-deny.map"
      })
      |> String.replace("bind *:80", "bind *:#{http}")
      |> String.replace("bind *:443", "bind *:#{https}")

    File.write!(
      Path.join(dir, "haproxy.cfg"),
      cfg <>
        "\nbackend be_core\n    server s1 127.0.0.1:#{core}\n" <>
        "\nbackend be_test_site\n    server s1 127.0.0.1:#{test_site}\n"
    )

    run = fn args -> System.cmd("podman", args, stderr_to_stdout: true) end
    vol = ["--user", "root", "-v", "#{dir}:/etc/haproxy:Z", @image]

    {out, code} =
      run.(["run", "--rm"] ++ vol ++ ["haproxy", "-c", "-f", "/etc/haproxy/haproxy.cfg"])

    if code != 0, do: raise("haproxy -c failed:\n" <> out)

    name = "b21-edge-#{System.unique_integer([:positive])}"

    {_, 0} =
      run.(
        ["run", "-d", "--rm", "--name", name, "--network", "host"] ++
          vol ++ ["haproxy", "-f", "/etc/haproxy/haproxy.cfg"]
      )

    on_exit(fn ->
      System.cmd("podman", ["rm", "-f", name], stderr_to_stdout: true)
      File.rm_rf!(dir)
    end)

    wait_for_port(https, name)
    %{https: https}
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

  defp status(ctx, path, host \\ @host) do
    Req.get!("https://127.0.0.1:#{ctx.https}#{path}",
      headers: [{"host", host}],
      connect_options: [transport_opts: [verify: :verify_none]],
      retry: false,
      decode_body: false
    ).status
  end

  defp robots(ctx, host) do
    "https://127.0.0.1:#{ctx.https}/"
    |> Req.get!(
      headers: [{"host", host}],
      connect_options: [transport_opts: [verify: :verify_none]],
      retry: false,
      decode_body: false
    )
    |> Req.Response.get_header("x-robots-tag")
  end

  test "B-26: a test site's responses carry noindex; a live site's don't", ctx do
    assert robots(ctx, @test_host) == ["noindex, nofollow"]
    assert robots(ctx, @host) == []
  end

  test "the declared path and everything below it is refused from outside", ctx do
    for path <- ["/api/cron/job", "/api/cron/job/", "/api/cron/job/x", "/api/cron/job?token=1"] do
      assert status(ctx, path) == 404, path
    end
  end

  test "spelling variants of the path are refused too", ctx do
    for path <- [
          "//api/cron/job",
          "/api//cron/job",
          "/api/cron/./job",
          "/api/cron/%6Aob",
          "/API/CRON/JOB",
          "/api/cron/job%2F"
        ] do
      assert status(ctx, path) == 404, path
    end

    assert status(ctx, "/api/cron/job", @host <> ":443") == 404
  end

  test "a malformed escape (url_dec fails) is still not served", ctx do
    # Req refuses to send it, so it goes over a raw socket. HAProxy may reject
    # it itself (400); either way the app never sees it.
    assert raw_status(ctx, "/api/cron/job/%zz") in [400, 404]
  end

  defp raw_status(ctx, target) do
    {:ok, s} =
      :ssl.connect(
        ~c"127.0.0.1",
        ctx.https,
        [verify: :verify_none, active: false, mode: :binary],
        5_000
      )

    :ok = :ssl.send(s, "GET #{target} HTTP/1.1\r\nHost: #{@host}\r\nConnection: close\r\n\r\n")
    {:ok, "HTTP/1.1 " <> <<code::binary-size(3)>> <> _} = :ssl.recv(s, 0, 5_000)
    :ssl.close(s)
    String.to_integer(code)
  end

  test "other paths, sibling names and other hosts are served", ctx do
    assert status(ctx, "/api/cron/jobs") == 200
    assert status(ctx, "/api/cron/other") == 200
    assert status(ctx, "/api/cron") == 200
    assert status(ctx, "/") == 200
    assert status(ctx, "/api/cron/job", @other) == 200
  end
end
