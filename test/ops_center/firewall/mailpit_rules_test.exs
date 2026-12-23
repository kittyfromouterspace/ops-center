defmodule OpsCenter.Firewall.MailpitRulesTest do
  @moduledoc """
  B-25: the nftables rules for the Mailpit host service, rendered for the
  example inventory and checked against the declared flow matrix extended by
  exactly the flows Mailpit needs. The block comes from the real template, so
  a change there is checked here.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Firewall.Check
  alias OpsCenter.Firewall.NftText

  @template Path.expand(
              "../../../infrastructure/roles/nftables/templates/nftables.conf.j2",
              __DIR__
            )
  @defaults Path.expand("../../../infrastructure/roles/nftables/defaults/main.yml", __DIR__)
  @fixture Path.expand("../../fixtures/firewall/example_render.nft", __DIR__)
  @matrix Path.expand("../../../infrastructure/firewall/flow_matrix.json", __DIR__)

  @begin "{% if nftables_mailpit_enabled | default(false) | bool %}"
  @compute_wg "{{ groups['compute'] | map('extract', hostvars) | map(attribute='wireguard_ip') | list | join(', ') }}"

  # The template's Mailpit block, rendered with the example inventory's values
  # (server1: bridge 172.20.1.0/24; compute hosts 10.80.1.1 and 10.80.2.1).
  defp rendered_block do
    template = File.read!(@template)
    assert template =~ @begin, "the Mailpit block must be guarded by nftables_mailpit_enabled"
    [_, rest] = String.split(template, @begin, parts: 2)
    [block, _] = String.split(rest, "{% endif %}", parts: 2)

    block
    |> String.replace("{{ fc_bridge_subnet }}", "172.20.1.0/24")
    |> String.replace("{{ nftables_mailpit_smtp_port }}", "1025")
    |> String.replace("{{ nftables_mailpit_direct_port }}", "1026")
    |> String.replace(@compute_wg, "10.80.1.1, 10.80.2.1")
    |> tap(fn b -> refute b =~ "{{", "unrendered variable left in: #{b}" end)
  end

  defp with_mailpit(text) do
    String.replace(
      text,
      ~r/(type filter hook input priority 0; policy drop;\n)/,
      "\\1" <> rendered_block(),
      global: false
    )
  end

  defp matrix_with_mailpit do
    m = Check.load_matrix(@matrix)
    add = fn m, zone, port -> update_in(m, ["allow", zone], &(&1 ++ [port])) end

    m
    |> add.("guest", "tcp/1025")
    |> add.("guest_rpc", "tcp/1025")
    |> add.("mesh_host", "tcp/1026")
    |> Map.update(
      "probe",
      ["tcp/1025", "tcp/1026", "tcp/8025"],
      &(&1 ++ ["tcp/1025", "tcp/1026", "tcp/8025"])
    )
  end

  test "the defaults keep it off" do
    d = YamlElixir.read_from_file!(@defaults)
    assert d["nftables_mailpit_enabled"] == false
    assert d["nftables_mailpit_smtp_port"] == 1025
    assert d["nftables_mailpit_direct_port"] == 1026
  end

  test "with Mailpit on, the render complies with the matrix plus exactly Mailpit's flows" do
    text = with_mailpit(File.read!(@fixture))
    assert {:ok, _cells} = Check.run(NftText.parse(text), matrix_with_mailpit(), wan: "eth0")
  end

  test "without the rules a guest cannot send mail (the matrix would catch a missing rule)" do
    assert {:error, findings} =
             Check.run(NftText.parse(File.read!(@fixture)), matrix_with_mailpit(), wan: "eth0")

    assert Enum.any?(findings, &match?(%{zone: "guest", port: 1025, got: :drop}, &1))
  end

  test "the block never opens the direct port or the UI to guests or the internet" do
    block = rendered_block()
    refute block =~ "8025"
    refute block =~ ~r/iif(name)? "?eth0/
    [direct_rule] = block |> String.split("\n") |> Enum.filter(&(&1 =~ "1026"))
    assert direct_rule =~ "ip saddr { 10.80.1.1, 10.80.2.1 }"
    refute direct_rule =~ "172.20."
  end
end
