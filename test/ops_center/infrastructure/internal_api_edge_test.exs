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
