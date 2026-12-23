defmodule OpsCenter.Infrastructure.InternalApiEdgeTest do
  @moduledoc """
  `/api/internal` answers to a bearer that every host and guest holds (the
  shared INTERNAL_API_TOKEN, or a grant). Every legitimate caller is a fleet
  machine: hosts from their public address, guests from their VM bridge or the
  mesh. So the public edge refuses the path to anyone else, whatever bearer
  they send: a leaked bearer is then useless from outside.

  The allowed sources are derived from the inventory, not a hand-kept list: a
  host is allowed the moment it joins the inventory.
  """
  use ExUnit.Case, async: true

  @template Path.expand(
              "../../../infrastructure/roles/haproxy/templates/haproxy-base.cfg.j2",
              __DIR__
            )
  @defaults Path.expand("../../../infrastructure/roles/haproxy/defaults/main.yml", __DIR__)

  setup_all do
    %{https: frontend(File.read!(@template), "ft_https")}
  end

  test "ft_https refuses /api/internal unless the source is a fleet machine", %{https: https} do
    assert https =~ ~r/acl is_internal_api path_beg \/api\/internal\//
    assert https =~ ~r/http-request deny deny_status 404 if is_internal_api !fleet_src/
  end

  test "fleet sources come from the inventory: host addresses, VM bridges, the mesh", %{
    https: https
  } do
    [acl] = Regex.run(~r/acl fleet_src src (.*)/, https, capture: :all_but_first)
    assert acl =~ "haproxy_internal_api_sources"

    template = File.read!(@template)
    assert template =~ "ansible_host"
    assert template =~ "fc_bridge_subnet"
    assert template =~ "nftables_mesh_cidr"
  end

  # Renders only the source-derivation block, with a shim for Ansible's
  # `match` test, so the list the edge would enforce is checked, not the text.
  @render_sources ~S"""
  import json, re, sys, jinja2
  tmpl, ctx = sys.argv[1], json.loads(sys.argv[2])
  src = open(tmpl).read()
  start = src.index("{%   set haproxy_internal_api_sources = ['127.0.0.1'] %}")
  end = src.index("| unique %}", start) + len("| unique %}")
  env = jinja2.Environment()
  env.tests["match"] = lambda v, p: re.match(p, str(v)) is not None
  block = src[start:end] + "{{ haproxy_internal_api_sources | join(' ') }}"
  print(env.from_string(block).render(**ctx).strip())
  """

  @jinja? System.find_executable("python3") != nil and
            match?({_, 0}, System.cmd("python3", ["-c", "import jinja2"], stderr_to_stdout: true))

  defp rendered_sources(ctx) do
    {out, 0} = System.cmd("python3", ["-c", @render_sources, @template, Jason.encode!(ctx)])
    out |> String.trim() |> String.split(" ")
  end

  @tag skip: if(@jinja?, do: false, else: "python3 with jinja2 is missing")
  test "a host's floating IP is a fleet source; an empty or missing one adds nothing" do
    sources =
      rendered_sources(%{
        groups: %{all: ["a", "b", "c", "d"]},
        hostvars: %{
          a: %{
            ansible_host: "192.0.2.10",
            fc_bridge_subnet: "172.20.1.0/24",
            floating_ip: "198.51.100.1"
          },
          b: %{
            ansible_host: "192.0.2.11",
            fc_bridge_subnet: "172.20.2.0/24",
            floating_ip: "198.51.100.2"
          },
          c: %{ansible_host: "192.0.2.12", floating_ip: ""},
          d: %{ansible_host: "192.0.2.10"}
        },
        nftables_mesh_cidr: "10.80.0.0/16",
        haproxy_internal_api_extra_sources: ["203.0.113.0/24", "198.51.100.1"]
      })

    assert Enum.sort(sources) ==
             Enum.sort([
               "127.0.0.1",
               "192.0.2.10",
               "172.20.1.0/24",
               "198.51.100.1",
               "192.0.2.11",
               "172.20.2.0/24",
               "198.51.100.2",
               "192.0.2.12",
               "10.80.0.0/16",
               "203.0.113.0/24"
             ])

    refute "" in sources
  end

  test "the rule is on by default and can be switched off for proxied setups" do
    assert File.read!(@defaults) =~ ~r/^haproxy_internal_api_fleet_only: true$/m
  end

  test "the hot-upgrade path is never served through the edge" do
    defaults = File.read!(@defaults)

    [list] =
      Regex.run(~r/^haproxy_edge_denied_paths:\n((?:  .*\n)+)/m, defaults, capture: :all_but_first)

    assert list =~ ~r/^  - \/runtime-upgrade$/m
    assert list =~ ~r/^  - \/metrics$/m
  end

  test "the deny runs before any backend is chosen", %{https: https} do
    {deny, _} = :binary.match(https, "deny deny_status 404 if is_internal_api")
    {route, _} = :binary.match(https, "use_backend")
    assert deny < route
  end

  defp frontend(template, name) do
    [_, rest] = String.split(template, "frontend #{name}\n", parts: 2)
    rest |> String.split(~r/\n(frontend|backend) /, parts: 2) |> hd()
  end
end
