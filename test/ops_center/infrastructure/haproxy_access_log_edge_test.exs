defmodule OpsCenter.Infrastructure.HAProxyAccessLogEdgeTest do
  @moduledoc """
  B-33: against a real HAProxy 2.8 (podman) running the rendered
  `haproxy-base.cfg.j2`, a request whose URL and Referer carry a token is
  logged with neither, and the line still parses as `Traffic.LogLine`.

  Excluded by default (`:external_containers`); run with
  `mix test --only external_containers test/ops_center/infrastructure/haproxy_access_log_edge_test.exs`.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Traffic.LogLine

  @moduletag :external_containers
  @moduletag timeout: 180_000

  @image "docker.io/library/haproxy:2.8"
  @host "app.example.test"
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

  defmodule Stub do
    @moduledoc false
    @behaviour Plug

    def init(opts), do: opts
    def call(conn, _), do: Plug.Conn.send_resp(conn, 200, "ok")
  end

  setup_all do
    if System.find_executable("podman") == nil or System.find_executable("python3") == nil,
      do: raise("needs podman and python3")

    dir = Path.join(System.tmp_dir!(), "b33_edge_#{System.unique_integer([:positive])}")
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

    for {file, body} <- [
          {"cloudflare-ips.lst", ""},
          {"domains-wildcard.map", ""},
          {"paths.map", ""},
          {"cron-deny.map", ""},
          {"stage-live.map", ""}
        ],
        do: File.write!(Path.join(dir, file), body)

    core = start_stub()
    [http, https] = free_ports(2)
    File.write!(Path.join(dir, "domains.map"), "#{@host} be_core\n")

    cfg =
      dir
      |> render(%{
        haproxy_static_edge: true,
        haproxy_paths_map: "/etc/haproxy/paths.map",
        haproxy_cron_deny_map: "/etc/haproxy/cron-deny.map"
      })
      # Read the access log from the container's stdout instead of /dev/log.
      |> String.replace(
        "    log /dev/log local0\n    log /dev/log local1 notice\n",
        "    log stdout format raw local0\n"
      )
      |> String.replace("bind *:80", "bind *:#{http}")
      |> String.replace("bind *:443", "bind *:#{https}")

    assert cfg =~ "log stdout format raw local0"

    File.write!(
      Path.join(dir, "haproxy.cfg"),
      cfg <> "\nbackend be_core\n    server s1 127.0.0.1:#{core}\n"
    )

    run = fn args -> System.cmd("podman", args, stderr_to_stdout: true) end
    vol = ["--user", "root", "-v", "#{dir}:/etc/haproxy:Z", @image]

    {out, code} =
      run.(["run", "--rm"] ++ vol ++ ["haproxy", "-c", "-f", "/etc/haproxy/haproxy.cfg"])

    if code != 0, do: raise("haproxy -c failed:\n" <> out)

    name = "b33-edge-#{System.unique_integer([:positive])}"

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
    %{http: http, https: https, name: name}
  end

  test "a token in the URL or the Referer never reaches the access log", ctx do
    resp =
      Req.get!(
        "https://127.0.0.1:#{ctx.https}/api/webhooks/ticketing/jira?token=URL-SECRET-B33&a=b",
        headers: [
          {"host", @host},
          {"referer", "https://#{@host}/reset?token=REFERER-SECRET-B33"},
          {"user-agent", "Mozilla/5.0 b33"}
        ],
        connect_options: [transport_opts: [verify: :verify_none]],
        retry: false
      )

    assert resp.status == 200

    redirect =
      Req.get!("http://127.0.0.1:#{ctx.http}/x?token=PORT80-SECRET-B33",
        headers: [{"host", @host}],
        redirect: false,
        retry: false
      )

    assert redirect.status == 301

    logs = wait_for_log(ctx.name, ~r/ft_http .*"GET \/x HTTP/)

    refute logs =~ "URL-SECRET-B33"
    refute logs =~ "REFERER-SECRET-B33"
    refute logs =~ "PORT80-SECRET-B33"

    [https_line] = Regex.run(~r/^.* ft_https~? be_core\/.*$/m, logs)
    assert {:ok, line} = LogLine.parse(https_line)
    assert line.path == "/api/webhooks/ticketing/jira"
    assert line.query == nil
    assert line.host == @host
    assert line.referer == "https://#{@host}/reset"
    assert line.user_agent == "Mozilla/5.0 b33"
  end

  defp wait_for_log(name, pattern, tries \\ 50) do
    {logs, _} = System.cmd("podman", ["logs", name], stderr_to_stdout: true)

    cond do
      logs =~ pattern ->
        logs

      tries > 0 ->
        Process.sleep(100)
        wait_for_log(name, pattern, tries - 1)

      true ->
        flunk("no matching access-log line:\n" <> logs)
    end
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
    out |> File.read!() |> String.replace(" group fusebox", "")
  end

  defp start_stub do
    {:ok, pid} =
      Bandit.start_link(plug: {Stub, []}, ip: {127, 0, 0, 1}, port: 0, startup_log: false)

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
end
