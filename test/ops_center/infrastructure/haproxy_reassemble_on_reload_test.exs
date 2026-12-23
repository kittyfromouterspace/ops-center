defmodule OpsCenter.Infrastructure.HAProxyReassembleOnReloadTest do
  @moduledoc """
  B-5194: HAProxy loads `/etc/haproxy/haproxy.cfg`, which only Fusebox writes
  (`Fusebox.HAProxy.assemble_and_reload`, from the role's `haproxy-base.cfg`
  and the service snippets). A plain `systemctl reload haproxy` from the role's
  handler or the certbot hook reloaded the old assembled file: a base change
  never went live, and server addresses Fusebox had changed went back to old
  values (DOWN until its B-979 repair).

  Both now run `haproxy-reassemble`, which calls
  `assemble_and_reload(force: true)` over `fusebox-ctl eval` (reassemble,
  validate, save server state, reload). Without fusebox-ctl (a fresh host) it
  falls back to a plain reload; if Fusebox is there but fails, it fails rather
  than reload a stale file.

  The script tests need python3 with jinja2 and yaml (rendering), bash and
  coreutils `timeout`.
  """
  use ExUnit.Case, async: true

  @role Path.expand("../../../infrastructure/roles/haproxy", __DIR__)
  @script "/usr/local/sbin/haproxy-reassemble"

  @render ~S"""
  import json, sys, yaml, jinja2
  defaults, tmpl, out, overrides = sys.argv[1:5]
  env = jinja2.Environment(loader=jinja2.FileSystemLoader(tmpl.rsplit('/', 1)[0]))
  vars = yaml.safe_load(open(defaults))
  vars.update(json.loads(overrides))
  open(out, 'w').write(env.get_template(tmpl.rsplit('/', 1)[1]).render(**vars))
  """

  defp renderer? do
    System.find_executable("python3") != nil and
      match?({_, 0}, System.cmd("python3", ["-c", "import jinja2, yaml"], stderr_to_stdout: true))
  end

  defp tasks, do: File.read!(Path.join(@role, "tasks/main.yml"))

  # The task block that starts with `- name: <name>`.
  defp task(name) do
    [_, block] = String.split(tasks(), "- name: " <> name, parts: 2)
    [block | _] = String.split(block, "\n- name:", parts: 2)
    block
  end

  describe "role wiring" do
    test "the Reload haproxy handler runs the reassemble script" do
      handlers = File.read!(Path.join(@role, "handlers/main.yml"))
      [_, block] = String.split(handlers, "- name: Reload haproxy\n", parts: 2)
      [block | _] = String.split(block, "\n- name:", parts: 2)
      assert block =~ "ansible.builtin.command: #{@script}"
      refute block =~ "state: reloaded"
    end

    test "a base config change notifies the handler" do
      assert task("Deploy HAProxy base config") =~ "notify: Reload haproxy"
    end

    test "installs the script root-owned and executable, before anything notifies the handler" do
      block = task("Install the HAProxy reassemble script")
      assert block =~ "src: haproxy-reassemble.sh.j2"
      assert block =~ "dest: #{@script}"
      assert block =~ "owner: root"
      assert block =~ ~s(mode: "0755")

      {install, _} = :binary.match(tasks(), "- name: Install the HAProxy reassemble script")
      {first_notify, _} = :binary.match(tasks(), "notify: Reload haproxy")
      assert install < first_notify
    end

    test "the certbot hook reassembles instead of a plain reload" do
      hook = File.read!(Path.join(@role, "templates/certbot-deploy-hook.sh.j2"))
      assert hook =~ @script
      refute hook =~ ~r/^\s*systemctl reload haproxy/m
    end
  end

  describe "reassemble script" do
    @describetag :tmp_dir

    defp script(dir, overrides \\ %{}) do
      out = Path.join(dir, "haproxy-reassemble")

      {msg, code} =
        System.cmd(
          "python3",
          [
            "-I",
            "-c",
            @render,
            Path.join(@role, "defaults/main.yml"),
            Path.join(@role, "templates/haproxy-reassemble.sh.j2"),
            out,
            Jason.encode!(overrides)
          ],
          stderr_to_stdout: true
        )

      assert code == 0, msg
      File.chmod!(out, 0o755)
      out
    end

    defp stub(dir, name, body) do
      path = Path.join(dir, name)
      File.write!(path, "#!/bin/bash\n" <> body <> "\n")
      File.chmod!(path, 0o755)
      path
    end

    # A systemctl stand-in that records its arguments.
    defp systemctl(dir), do: stub(dir, "systemctl", ~s(echo "$@" >> '#{dir}/systemctl.calls'))
    defp systemctl_calls(dir), do: File.read(Path.join(dir, "systemctl.calls"))

    defp run(script, ctl, sysctl) do
      System.cmd(script, [],
        env: [{"FUSEBOX_CTL", ctl}, {"SYSTEMCTL", sysctl}],
        stderr_to_stdout: true
      )
    end

    test ":ok from Fusebox: exit 0, forced reassembly, no plain reload", %{tmp_dir: dir} do
      if renderer?() do
        ctl = stub(dir, "fusebox-ctl", ~s(printf '%s\\n' "$@" > '#{dir}/ctl.args'; echo ':ok'))
        assert {_, 0} = run(script(dir), ctl, systemctl(dir))
        args = File.read!(Path.join(dir, "ctl.args"))
        assert args =~ "eval\n"
        assert args =~ "Fusebox.HAProxy.assemble_and_reload(force: true)"
        assert {:error, :enoent} = systemctl_calls(dir)
      end
    end

    test "no fusebox-ctl (fresh host): plain reload, exit 0", %{tmp_dir: dir} do
      if renderer?() do
        {out, 0} = run(script(dir), Path.join(dir, "absent"), systemctl(dir))
        assert {:ok, "reload haproxy\n"} = systemctl_calls(dir)
        assert out =~ "plain reload"
      end
    end

    test "an error from Fusebox fails and does not fall back", %{tmp_dir: dir} do
      if renderer?() do
        ctl = stub(dir, "fusebox-ctl", ~s(echo '{:error, {:validate_failed, "line 3"}}'))
        {out, 1} = run(script(dir), ctl, systemctl(dir))
        assert out =~ "validate_failed"
        assert {:error, :enoent} = systemctl_calls(dir)
      end
    end

    test "a failing fusebox-ctl (node down) fails and does not fall back", %{tmp_dir: dir} do
      if renderer?() do
        ctl = stub(dir, "fusebox-ctl", "echo 'nodedown' >&2; exit 1")
        {out, 1} = run(script(dir), ctl, systemctl(dir))
        assert out =~ "nodedown"
        assert {:error, :enoent} = systemctl_calls(dir)
      end
    end

    test "a hang is cut off by the timeout and fails", %{tmp_dir: dir} do
      if renderer?() do
        ctl = stub(dir, "fusebox-ctl", "sleep 30")
        t0 = System.monotonic_time(:millisecond)
        {out, 1} = run(script(dir, %{haproxy_reassemble_timeout: 1}), ctl, systemctl(dir))
        assert System.monotonic_time(:millisecond) - t0 < 8_000
        assert out =~ "timed out"
        assert {:error, :enoent} = systemctl_calls(dir)
      end
    end
  end
end
