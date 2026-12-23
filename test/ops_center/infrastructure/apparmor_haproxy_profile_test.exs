defmodule OpsCenter.Infrastructure.AppArmorHaproxyProfileTest do
  @moduledoc """
  B-5198: the `haproxy` AppArmor profile (roles/apparmor, B-2720) attaches to
  `/usr/sbin/haproxy`, which also runs the read-replica proxy
  (roles/pg_replica_proxy). Its external health check must be in the profile,
  or enforce mode marks every replica DOWN.

  HAProxy sets no_new_privs, so the check cannot switch to a child profile:
  it runs under this one (`ix`).

  Rendering needs python3 with jinja2 and yaml.
  """
  use ExUnit.Case, async: true

  @roles Path.expand("../../../infrastructure/roles", __DIR__)
  @template Path.join(@roles, "apparmor/templates/usr.sbin.haproxy.j2")
  @defaults Path.join(@roles, "apparmor/defaults/main.yml")

  @render ~S"""
  import json, sys, yaml, jinja2
  defaults, tmpl, mode = sys.argv[1:4]
  env = jinja2.Environment(loader=jinja2.FileSystemLoader(tmpl.rsplit('/', 1)[0]))
  vars = yaml.safe_load(open(defaults))
  vars['apparmor_profiles']['haproxy']['mode'] = mode
  sys.stdout.write(env.get_template(tmpl.rsplit('/', 1)[1]).render(**vars))
  """

  # Checked when the module compiles: without the renderer, the module is skipped.
  @renderer? System.find_executable("python3") != nil and
               match?(
                 {_, 0},
                 System.cmd("python3", ["-c", "import jinja2, yaml"], stderr_to_stdout: true)
               )
  if !@renderer?, do: @moduletag(skip: "python3 with jinja2 and yaml is missing")

  defp render(mode) do
    {out, 0} = System.cmd("python3", ["-c", @render, @defaults, @template, mode])
    out
  end

  # Rules, one per line, without comments.
  defp rules(profile) do
    profile
    |> String.split("\n")
    |> Enum.map(&(&1 |> String.replace(~r/#.*$/, "") |> String.trim()))
    |> Enum.reject(&(&1 == ""))
  end

  defp has_rule?(profile, rule), do: rule in rules(profile)

  defp shebang_interpreter(path) do
    [first | _] = path |> File.read!() |> String.split("\n", parts: 2)
    "#!" <> rest = first
    rest |> String.split(" ") |> hd()
  end

  @check_script Path.join(@roles, "pg_replica_proxy/templates/pg-replica-check.j2")
  # B-5210: the follower tier's check (pg_replica_proxy_prefer_replica).
  @follower_script Path.join(@roles, "pg_replica_proxy/templates/pg-replica-check-follower.j2")
  @quorum_helper Path.join(@roles, "pgbouncer/files/patroni-quorum-leader")
  @proxy_cfg Path.join(@roles, "pg_replica_proxy/templates/pg-replica-proxy.cfg.j2")

  describe "the read-replica proxy's health check" do
    setup do
      %{profile: render("complain")}
    end

    test "both scripts and their interpreters run under this profile", %{profile: p} do
      assert has_rule?(p, "/usr/local/bin/pg-replica-check rix,")
      assert has_rule?(p, "/usr/local/bin/pg-replica-check-follower rix,")
      assert has_rule?(p, "/usr/local/bin/patroni-quorum-leader rix,")

      for sh <- ~w(/bin/sh /usr/bin/sh /usr/bin/dash /bin/dash) do
        assert has_rule?(p, "#{sh} ix,"), "#{sh} missing"
      end

      assert has_rule?(p, "/usr/bin/python3* ix,")
      assert has_rule?(p, "include <abstractions/python>")
      assert has_rule?(p, "/usr/local/lib/python3*/dist-packages/ r,")
    end

    test "nothing leaves the profile or switches to another one", %{profile: p} do
      for r <- rules(p), String.match?(r, ~r/^\/\S+\s+\S*[uUcCpP]x\b/) do
        flunk("unexpected transition rule: #{r}")
      end
    end

    test "the replica proxy's pid file and stats socket", %{profile: p} do
      assert has_rule?(p, "/run/pg-replica-proxy.pid rwk,")
      assert has_rule?(p, "/run/pg-replica-proxy.sock{,.*} rwkl,")
    end

    test "HAProxy start-up reads", %{profile: p} do
      assert has_rule?(p, "/sys/kernel/mm/transparent_hugepage/enabled r,")
      assert has_rule?(p, "/sys/devices/system/node/ r,")
      assert has_rule?(p, "/dev/shm/haproxy_startup_logs_* rwk,")
    end

    test "both modes render; complain sets the flag, enforce does not" do
      assert render("complain") =~ "profile haproxy /usr/sbin/haproxy flags=(complain) {"
      assert render("enforce") =~ "profile haproxy /usr/sbin/haproxy {"
    end
  end

  # B-5219: what a start, a reload or an Ansible deploy needs. These only show
  # up on those events, so the steady state looked clean while enforce would
  # have stopped HAProxy binding its sockets.
  describe "start-up, reload and deploy paths" do
    setup do
      %{profile: render("complain")}
    end

    # Every unix socket a confined instance binds. `stats socket` lines in the
    # role templates (the main one through `haproxy_stats_socket`), plus the
    # master CLI socket Debian's unit passes as `-S /run/haproxy-master.sock`.
    # AppArmor sees /var/run through its symlink as /run.
    defp bound_sockets do
      [main_socket] =
        Regex.run(
          ~r/^haproxy_stats_socket:\s*"?([^"\s]+)"?\s*$/m,
          File.read!(Path.join(@roles, "haproxy/defaults/main.yml")),
          capture: :all_but_first
        )

      @roles
      |> Path.join("*/templates/*.j2")
      |> Path.wildcard()
      |> Enum.flat_map(fn tmpl ->
        ~r/^\s*stats socket (\{\{\s*\w+\s*\}\}|\S+)/m
        |> Regex.scan(File.read!(tmpl), capture: :all_but_first)
        |> List.flatten()
      end)
      |> Enum.map(fn
        "{{" <> _ = var ->
          assert var =~ "haproxy_stats_socket", "unknown socket variable #{var}"
          main_socket

        path ->
          path
      end)
      |> Kernel.++(["/run/haproxy-master.sock"])
      |> Enum.map(&String.replace_prefix(&1, "/var/run/", "/run/"))
      |> Enum.uniq()
    end

    test "every bound socket, with its tmp/bak siblings and the hard link", %{profile: p} do
      socks = bound_sockets()
      assert "/run/haproxy.sock" in socks
      assert "/run/pg-replica-proxy.sock" in socks
      assert "/run/haproxy-master.sock" in socks

      for sock <- socks do
        assert has_rule?(p, "#{sock}{,.*} rwkl,"), "#{sock}{,.*} rwkl, missing"
      end
    end

    test "start-up DMI reads", %{profile: p} do
      assert has_rule?(p, "/sys/devices/virtual/dmi/id/* r,")
    end

    test "Ansible's haproxy -c validate reads its temp file as root", %{profile: p} do
      validating =
        @roles
        |> Path.join("*/tasks/*.yml")
        |> Path.wildcard()
        |> Enum.filter(&(File.read!(&1) =~ ~r/validate:\s*"?haproxy -c/))

      assert validating != [], "expected roles that validate with haproxy -c"
      assert has_rule?(p, "@{HOME}/.ansible/tmp/ansible-tmp-*/.source* r,")
      assert has_rule?(p, "capability dac_read_search,")
    end
  end

  describe "parity with what the replica proxy actually runs" do
    setup do
      %{profile: render("complain")}
    end

    test "every external-check command in the proxy config is a script the profile allows", %{
      profile: p
    } do
      cmds =
        ~r/external-check command (\S+)/
        |> Regex.scan(File.read!(@proxy_cfg), capture: :all_but_first)
        |> List.flatten()

      assert "/usr/local/bin/pg-replica-check" in cmds
      assert "/usr/local/bin/pg-replica-check-follower" in cmds

      for cmd <- cmds, do: assert(has_rule?(p, "#{cmd} rix,"), "#{cmd} not allowed")
    end

    test "the check scripts exec the helper the profile allows", %{profile: p} do
      for script <- [@check_script, @follower_script] do
        [target] = Regex.run(~r/^exec (\S+)/m, File.read!(script), capture: :all_but_first)
        assert has_rule?(p, "#{target} rix,")
      end
    end

    test "the scripts' interpreters are allowed", %{profile: p} do
      for script <- [@check_script, @follower_script] do
        assert shebang_interpreter(script) in ~w(/bin/sh /usr/bin/sh /usr/bin/dash /bin/dash)
        assert has_rule?(p, "#{shebang_interpreter(script)} ix,")
      end

      assert String.starts_with?(shebang_interpreter(@quorum_helper), "/usr/bin/python3")
    end
  end
end
