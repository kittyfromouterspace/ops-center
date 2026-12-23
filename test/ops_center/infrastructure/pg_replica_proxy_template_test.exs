defmodule OpsCenter.Infrastructure.PgReplicaProxyTemplateTest do
  @moduledoc """
  B-5210: `pg_replica_proxy_prefer_replica` adds a followers-first tier to the
  read-replica proxy. `off` keeps today's single backend; `in_site` and
  `any_site` route reads to a confirmed streaming replica while one is UP and
  fall back to the existing backend (which admits the leader) otherwise.

  The fixture is the shape that motivated it: each compute host its own site,
  the db voter sharing a site with the second host.

  Rendering needs python3 with jinja2 and yaml.
  """
  use ExUnit.Case, async: true

  @role Path.expand("../../../infrastructure/roles/pg_replica_proxy", __DIR__)

  @render ~S"""
  import json, sys, yaml, jinja2
  role, tmpl, mode, me = sys.argv[1:5]
  env = jinja2.Environment(loader=jinja2.FileSystemLoader(role + '/templates'),
                           undefined=jinja2.StrictUndefined)
  vars = yaml.safe_load(open(role + '/defaults/main.yml'))
  hosts = {
    'node1': {'wireguard_ip': '10.0.0.1', 'site': 'a'},
    'node2': {'wireguard_ip': '10.0.0.2', 'site': 'b'},
    'voter3': {'wireguard_ip': '10.0.0.3', 'site': 'b'},
  }
  vars.update(
    ansible_managed='managed',
    pg_replica_proxy_bind_ip='192.0.2.1',
    groups={'compute': ['node1', 'node2'], 'db_voters': ['voter3']},
    hostvars=hosts,
    inventory_hostname=me,
  )
  if mode != 'default':
    vars['pg_replica_proxy_prefer_replica'] = mode
  sys.stdout.write(env.get_template(tmpl).render(**vars))
  """

  @renderer? System.find_executable("python3") != nil and
               match?(
                 {_, 0},
                 System.cmd("python3", ["-c", "import jinja2, yaml"], stderr_to_stdout: true)
               )
  if !@renderer?, do: @moduletag(skip: "python3 with jinja2 and yaml is missing")

  defp render(tmpl, mode, me \\ "node1") do
    {out, 0} = System.cmd("python3", ["-c", @render, @role, tmpl, mode, me])
    out
  end

  defp cfg(mode, me \\ "node1"), do: render("pg-replica-proxy.cfg.j2", mode, me)

  # The lines of one section ("backend pg_replica", "frontend pg_replica_in"),
  # trimmed, comments dropped, up to the next blank-line-separated section.
  defp section(cfg, header) do
    cfg
    |> String.split("\n")
    |> Enum.drop_while(&(String.trim(&1) != header))
    |> Enum.drop(1)
    |> Enum.take_while(&(not String.match?(&1, ~r/^\S/)))
    |> Enum.map(&(&1 |> String.replace(~r/#.*$/, "") |> String.trim()))
    |> Enum.reject(&(&1 == ""))
  end

  defp servers(lines), do: Enum.filter(lines, &String.starts_with?(&1, "server "))

  describe "off (the default)" do
    test "one backend, today's site-aware servers, no follower tier" do
      for mode <- ["default", "off"] do
        c = cfg(mode)
        refute c =~ "pg_replica_followers"

        assert c
               |> section("frontend pg_replica_in")
               |> Enum.member?("default_backend pg_replica")

        refute Enum.any?(
                 section(c, "frontend pg_replica_in"),
                 &String.starts_with?(&1, "use_backend")
               )

        assert servers(section(c, "backend pg_replica")) == [
                 "server node1 10.0.0.1:5432 check",
                 "server node2 10.0.0.2:5432 check backup",
                 "server voter3 10.0.0.3:5432 check backup"
               ]
      end
    end

    test "the default value is off" do
      assert cfg("default") == cfg("off")
    end
  end

  describe "in_site" do
    test "followers are the in-site members only; the fallback backend is unchanged" do
      c = cfg("in_site")

      assert servers(section(c, "backend pg_replica_followers")) == [
               "server node1 10.0.0.1:5432 check"
             ]

      assert servers(section(c, "backend pg_replica")) ==
               servers(section(cfg("off"), "backend pg_replica"))

      # From node2's side, both site-b members are followers.
      assert servers(section(cfg("in_site", "node2"), "backend pg_replica_followers")) == [
               "server node2 10.0.0.2:5432 check",
               "server voter3 10.0.0.3:5432 check"
             ]
    end
  end

  describe "any_site" do
    test "cross-site replicas join the followers as backup, before the in-site leader" do
      c = cfg("any_site")

      assert servers(section(c, "backend pg_replica_followers")) == [
               "server node1 10.0.0.1:5432 check",
               "server node2 10.0.0.2:5432 check backup",
               "server voter3 10.0.0.3:5432 check backup"
             ]
    end
  end

  describe "the follower tier (in_site and any_site)" do
    test "the frontend prefers it while it has a server UP" do
      for mode <- ~w(in_site any_site) do
        fe = section(cfg(mode), "frontend pg_replica_in")
        assert "use_backend pg_replica_followers if { nbsrv(pg_replica_followers) gt 0 }" in fe
        assert "default_backend pg_replica" in fe
      end
    end

    test "it checks with the follower script and keeps the failover behaviour" do
      for mode <- ~w(in_site any_site) do
        be = section(cfg(mode), "backend pg_replica_followers")
        assert "option external-check" in be
        assert "external-check command /usr/local/bin/pg-replica-check-follower" in be
        assert "default-server inter 3s fall 2 rise 1 on-marked-down shutdown-sessions" in be
      end

      be = section(cfg("off"), "backend pg_replica")
      assert "external-check command /usr/local/bin/pg-replica-check" in be
    end
  end

  describe "the check scripts" do
    test "the follower script is the plain one plus --replica-only" do
      plain = render("pg-replica-check.j2", "off")
      follower = render("pg-replica-check-follower.j2", "off")

      [plain_exec] = Regex.run(~r/^exec .*$/m, plain)
      [follower_exec] = Regex.run(~r/^exec .*$/m, follower)

      assert follower_exec =~ "--replica-only"
      assert String.replace(follower_exec, " --replica-only", "") == plain_exec
    end

    test "the role deploys the follower script and rejects an unknown mode" do
      tasks = File.read!(Path.join(@role, "tasks/main.yml"))
      assert tasks =~ "src: pg-replica-check-follower.j2"
      assert tasks =~ "dest: /usr/local/bin/pg-replica-check-follower"
      assert tasks =~ "pg_replica_proxy_prefer_replica in ['off', 'in_site', 'any_site']"
    end
  end
end
