defmodule OpsCenter.AcmeContractTest do
  @moduledoc """
  Runtime certificates: certbot runs through a sudo rule that pins every flag,
  so the email and port the control plane passes must equal the ones Ansible
  wrote into that rule. A mismatch fails with `{:sudo_denied, ""}`.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  defp read(path), do: File.read!(Path.join(@root, path))

  test "runtime.exs reads the ACME email and HTTP-01 port from the environment" do
    runtime = read("config/runtime.exs")
    assert runtime =~ ~s|System.get_env("ACME_EMAIL")|
    assert runtime =~ ~s|System.get_env("ACME_HTTP01_PORT")|
  end

  test "the Ansible-written env carries the inventory's ACME settings" do
    env = read("infrastructure/roles/firecracker/templates/ops-center.env.j2")
    assert env =~ "ACME_EMAIL={{ haproxy_acme_email"
    assert env =~ "ACME_HTTP01_PORT={{ haproxy_acme_http01_port"
  end

  test "the placeholders agree everywhere, so a default install can issue too" do
    defaults =
      YamlElixir.read_from_string!(read("infrastructure/roles/haproxy/defaults/main.yml"))

    sudoers = read("infrastructure/roles/fusebox/templates/sudoers.j2")

    email = defaults["haproxy_acme_email"]
    port = defaults["haproxy_acme_http01_port"]

    assert sudoers =~ "haproxy_acme_email | default('#{email}')"
    assert sudoers =~ "haproxy_acme_http01_port | default(#{port})"

    previous = Application.get_env(:ops_center, :acme_email)
    Application.delete_env(:ops_center, :acme_email)
    on_exit(fn -> if previous, do: Application.put_env(:ops_center, :acme_email, previous) end)
    assert OpsCenter.Site.acme_email() == email
  end
end
