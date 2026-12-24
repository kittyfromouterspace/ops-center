defmodule OpsCenter.Infrastructure.FuseboxHostGrantEnvTest do
  @moduledoc """
  B-39: the fusebox role writes the host's own internal-API credential
  (`OPS_CENTER_HOST_GRANT`) when the operator's secret store has one for this
  host, and nothing otherwise, so a host without one keeps the shared bearer.
  """
  use ExUnit.Case, async: true

  @template Path.expand("../../infrastructure/roles/fusebox/templates/env.j2", __DIR__)
  @defaults Path.expand("../../infrastructure/roles/fusebox/defaults/main.yml", __DIR__)

  test "the env file carries OPS_CENTER_HOST_GRANT only when one is set" do
    t = File.read!(@template)
    assert t =~ "{% if fusebox_host_grant | default('') | length > 0 %}"
    assert t =~ "OPS_CENTER_HOST_GRANT={{ fusebox_host_grant }}"
  end

  test "the grant is looked up per host from the secret store" do
    default = YamlElixir.read_from_file!(@defaults)["fusebox_host_grant"]
    assert default =~ "vault_host_grants"
    assert default =~ "inventory_hostname"
    assert default =~ "default('')"
  end

  @tag :jinja
  test "renders the line for a host with a grant and none for a host without" do
    snippet =
      @template
      |> File.read!()
      |> then(&Regex.run(~r/\{% if fusebox_host_grant.*?\{% endif %\}/s, &1))
      |> hd()

    render = fn grant ->
      {out, 0} =
        System.cmd("python3", [
          "-c",
          "import sys, jinja2; print(jinja2.Template(sys.argv[1]).render(fusebox_host_grant=sys.argv[2]))",
          snippet,
          grant
        ])

      out
    end

    assert render.("tok-for-test") =~ "OPS_CENTER_HOST_GRANT=tok-for-test"
    refute render.("") =~ "OPS_CENTER_HOST_GRANT"
  end
end
