defmodule OpsCenter.Infrastructure.HAProxyReloadSavesStateTest do
  @moduledoc """
  B-5194: every HAProxy reload saves the servers' check state first, whoever
  starts it (the role's handler, the certbot hook, an operator, Fusebox). The
  role's systemd drop-in redefines `ExecReload` so the save runs before the
  config check and the USR2; the save is `haproxy-save-server-state`, which
  calls `Fusebox.HAProxy.save_server_state()` over `fusebox-ctl eval` and never
  fails the reload.

  The render tests need python3 with jinja2 and yaml; the script tests need bash
  and coreutils `timeout`.
  """
  use ExUnit.Case, async: true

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

  defp renderer? do
    System.find_executable("python3") != nil and
      match?({_, 0}, System.cmd("python3", ["-c", "import jinja2, yaml"], stderr_to_stdout: true))
  end

  defp render(dir, template, overrides \\ %{}) do
    out = Path.join(dir, "rendered-#{System.unique_integer([:positive])}")

    {msg, code} =
      System.cmd(
        "python3",
        [
          "-I",
          "-c",
          @render,
          Path.join(@role, "defaults/main.yml"),
          Path.join(@role, "templates/#{template}"),
          out,
          Jason.encode!(overrides)
        ],
        stderr_to_stdout: true
      )

    assert code == 0, msg
    File.read!(out)
  end

  defp exec_reload_lines(unit) do
    unit
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "ExecReload="))
  end

  describe "systemd drop-in" do
    @describetag :tmp_dir

    test "resets ExecReload and runs save, check, USR2 in that order", %{tmp_dir: dir} do
      if renderer?() do
        lines = dir |> render("haproxy.service.j2") |> exec_reload_lines()

        assert [
                 "ExecReload=",
                 "ExecReload=-/usr/local/sbin/haproxy-save-server-state",
                 "ExecReload=/usr/sbin/haproxy -Ws -f $CONFIG -c -q $EXTRAOPTS",
                 "ExecReload=/bin/kill -USR2 $MAINPID"
               ] == lines
      end
    end

    test "keeps the restart policy (B-698)", %{tmp_dir: dir} do
      if renderer?() do
        unit = render(dir, "haproxy.service.j2")
        assert unit =~ "StartLimitIntervalSec=0"
        assert unit =~ "RestartSec=5s"
      end
    end
  end

  describe "role wiring" do
    test "installs the save script, root-owned and executable" do
      tasks = File.read!(Path.join(@role, "tasks/main.yml"))
      [_, block] = String.split(tasks, "- name: Install the server-state save script", parts: 2)
      [block | _] = String.split(block, "\n- name:", parts: 2)
      assert block =~ "src: haproxy-save-server-state.sh.j2"
      assert block =~ "dest: /usr/local/sbin/haproxy-save-server-state"
      assert block =~ ~s(mode: "0755")
      assert block =~ "owner: root"
    end

    test "the script is installed before the drop-in that calls it" do
      tasks = File.read!(Path.join(@role, "tasks/main.yml"))
      {script, _} = :binary.match(tasks, "- name: Install the server-state save script")
      {dropin, _} = :binary.match(tasks, "- name: Deploy HAProxy systemd override")
      assert script < dropin
    end

    test "systemd is reloaded before HAProxy (handler order)" do
      handlers = File.read!(Path.join(@role, "handlers/main.yml"))
      {sd, _} = :binary.match(handlers, "- name: Reload systemd")
      {hp, _} = :binary.match(handlers, "- name: Reload haproxy")
      assert sd < hp
    end
  end

  describe "save script" do
    @describetag :tmp_dir

    defp script(dir, overrides \\ %{}) do
      path = Path.join(dir, "haproxy-save-server-state")
      File.write!(path, render(dir, "haproxy-save-server-state.sh.j2", overrides))
      File.chmod!(path, 0o755)
      path
    end

    defp fake_ctl(dir, body) do
      path = Path.join(dir, "fusebox-ctl")
      File.write!(path, "#!/bin/bash\n" <> body <> "\n")
      File.chmod!(path, 0o755)
      path
    end

    defp run(script, ctl) do
      System.cmd(script, [], env: [{"FUSEBOX_CTL", ctl}], stderr_to_stdout: true)
    end

    test "calls save_server_state over fusebox-ctl eval and stays quiet on :ok", %{tmp_dir: dir} do
      if renderer?() do
        args = Path.join(dir, "args")
        ctl = fake_ctl(dir, ~s(printf '%s\\n' "$@" > #{args}; echo ':ok'))

        assert {"", 0} = run(script(dir), ctl)
        assert File.read!(args) =~ "eval\n"
        assert File.read!(args) =~ "Fusebox.HAProxy.save_server_state()"
      end
    end

    test "an error from Fusebox exits 0 and says so", %{tmp_dir: dir} do
      if renderer?() do
        ctl = fake_ctl(dir, ~s(echo '{:error, {:socket_connect_failed, :enoent}}'))
        {out, 0} = run(script(dir), ctl)
        assert out =~ "server state not saved"
        assert out =~ "socket_connect_failed"
      end
    end

    test "a failing fusebox-ctl exits 0 and says so", %{tmp_dir: dir} do
      if renderer?() do
        ctl = fake_ctl(dir, "echo 'node down' >&2; exit 1")
        {out, 0} = run(script(dir), ctl)
        assert out =~ "server state not saved"
      end
    end

    test "a missing fusebox-ctl exits 0 and says so", %{tmp_dir: dir} do
      if renderer?() do
        {out, 0} = run(script(dir), Path.join(dir, "absent"))
        assert out =~ "server state not saved"
      end
    end

    test "a hanging fusebox-ctl is cut off by the timeout", %{tmp_dir: dir} do
      if renderer?() do
        ctl = fake_ctl(dir, "sleep 30")
        t0 = System.monotonic_time(:millisecond)
        {out, 0} = run(script(dir, %{haproxy_save_state_timeout: 1}), ctl)
        assert System.monotonic_time(:millisecond) - t0 < 5_000
        assert out =~ "server state not saved"
      end
    end
  end
end
