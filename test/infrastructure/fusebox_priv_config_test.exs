defmodule OpsCenter.Infrastructure.FuseboxPrivConfigTest do
  @moduledoc """
  B-5119: the privileged helper's config names the VM subnets `dns-add` may
  point `.internal` names at (every Firecracker host's bridge subnet: names
  cover VMs on all hosts) and the unbound control socket.
  """
  use ExUnit.Case, async: true

  @template Path.expand("../../infrastructure/roles/fusebox/templates/priv.json.j2", __DIR__)
  @defaults Path.expand("../../infrastructure/roles/fusebox/defaults/main.yml", __DIR__)

  test "dns_subnets are every Firecracker host's bridge subnet" do
    t = File.read!(@template)
    assert t =~ ~s("dns_subnets": fusebox_priv_dns_subnets)

    defaults = YamlElixir.read_from_file!(@defaults)

    assert defaults["fusebox_priv_dns_subnets"] =~
             "groups['firecracker_hosts']"

    assert defaults["fusebox_priv_dns_subnets"] =~ "fc_bridge_subnet"
  end

  test "the control socket matches the unbound role's" do
    assert File.read!(@template) =~
             ~s("unbound_control_socket": fusebox_priv_unbound_control_socket)

    assert YamlElixir.read_from_file!(@defaults)["fusebox_priv_unbound_control_socket"] =~
             "unbound_control_socket"
  end
end
