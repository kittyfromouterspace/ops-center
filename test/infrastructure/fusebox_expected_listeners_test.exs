defmodule OpsCenter.Infrastructure.FuseboxExpectedListenersTest do
  @moduledoc """
  B-96: the host agent's expected-listener set follows from the host services
  the inventory enables on that host. The SQL, Redis and Mailpit roles added
  listeners nothing told the agent about, so `host_new_listener` fired on
  every host that ran them.
  """
  use ExUnit.Case, async: true

  @infra Path.expand("../../infrastructure", __DIR__)
  @template Path.join(@infra, "roles/fusebox/templates/env.j2")
  @defaults Path.join(@infra, "roles/fusebox/defaults/main.yml")

  @render """
  import json, sys, jinja2
  env = jinja2.Environment()
  env.filters["bool"] = lambda v: str(v).strip().lower() in ("true", "1", "yes", "on")
  print(env.from_string(sys.argv[1]).render(**json.loads(sys.argv[2])))
  """

  defp block do
    @template
    |> File.read!()
    |> then(
      &Regex.run(
        ~r/# Expected listeners \(B-96\).*?^FUSEBOX_EXPECTED_LISTENER_PORTS=[^\n]*/ms,
        &1
      )
    )
    |> case do
      [block] -> block
      nil -> flunk("env.j2 has no B-96 expected-listener block")
    end
  end

  defp ports(vars) do
    base = %{
      "groups" => %{"compute" => ["compute-1", "compute-2"], "build_hosts" => ["build-1"]},
      "inventory_hostname" => "compute-1",
      "fusebox_expected_listener_ports_extra" => []
    }

    {out, 0} =
      System.cmd("python3", ["-c", @render, block(), Jason.encode!(Map.merge(base, vars))])

    [_, list] = Regex.run(~r/^FUSEBOX_EXPECTED_LISTENER_PORTS=(.*)$/m, out)
    list |> String.split(",", trim: true) |> Enum.map(&String.to_integer/1)
  end

  @tag :jinja
  test "a compute host expects the SQL and Redis listeners by default" do
    assert ports(%{}) == [3306, 3307, 6379, 6380, 8011, 26_379, 33_061]
  end

  @tag :jinja
  test "a service that is turned off contributes no port" do
    assert ports(%{"mariadb_enabled" => false}) == [6379, 6380, 8011, 26_379]
    assert ports(%{"mariadb_enabled" => false, "redis_enabled" => false}) == []
  end

  @tag :jinja
  test "Mailpit: the frontend on every compute host, the container ports on its host only" do
    on = %{"mailpit_enabled" => true, "mariadb_enabled" => false, "redis_enabled" => false}

    # mailpit_host defaults to the first compute host.
    assert ports(on) == [1025, 1026, 8025]
    assert ports(Map.put(on, "inventory_hostname", "compute-2")) == [1025]

    assert ports(Map.merge(on, %{"mailpit_host" => "compute-2", "inventory_hostname" => "compute-2"})) ==
             [1025, 1026, 8025]
  end

  @tag :jinja
  test "a build host runs none of these services" do
    assert ports(%{"inventory_hostname" => "build-1", "mailpit_enabled" => true}) == []
  end

  @tag :jinja
  test "ports follow the roles' variables and the install's extras" do
    assert ports(%{
             "redis_enabled" => false,
             "mariadb_haproxy_port" => 13_306,
             "fusebox_expected_listener_ports_extra" => [9999, "3307"]
           }) == [3307, 8011, 9999, 13_306, 33_061]
  end

  test "the extras variable exists and defaults to none" do
    assert YamlElixir.read_from_file!(@defaults)["fusebox_expected_listener_ports_extra"] == []
  end

  test "nothing points the operator at the variable the scan never read" do
    for path <- [
          Path.join(@infra, "runbooks/host-new-listener.md"),
          Path.join(@infra, "roles/falco/defaults/main.yml"),
          Path.expand("../../lib/ops_center/monitoring/rules/host_new_listener.ex", __DIR__)
        ] do
      refute File.read!(path) =~ "host_expected_listening_ports",
             "#{path} still names the dead variable"
    end

    assert File.read!(Path.join(@infra, "runbooks/host-new-listener.md")) =~
             "fusebox_expected_listener_ports_extra"
  end
end
