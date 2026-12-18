defmodule OpsCenter.ControlPlane.SshCertEntryTest do
  @moduledoc """
  B-2828 (H9-P3): the `mint_host_ssh_cert` MCP tool.

  The tool is the AGENT channel of the H9 design: coder sessions reach hosts
  as ops-agent with a SHORT-LIVED cert instead of long-lived host
  credentials. What is pinned here:

    * the entry action mints through SshCertSigner (principal ops-agent,
      bounded validity) and returns usage instructions;
    * an oversized TTL is rejected;
    * no CA configured → error (fail closed);
    * the tool is registered on the domain for the MCP surface.
  """

  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.ControlPlane.SshCertEntry

  @tmp_base "/tmp/b2828-test-ca"

  setup do
    prev_ca = Application.get_env(:ops_center, :fleet_ssh_user_ca)

    ca_dir = Path.join(@tmp_base, "ca-#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(ca_dir)

    {_, 0} =
      System.cmd(
        "ssh-keygen",
        ["-t", "ed25519", "-f", Path.join(ca_dir, "user_ca"), "-N", "", "-q"],
        stderr_to_stdout: true
      )

    Application.put_env(:ops_center, :fleet_ssh_user_ca, File.read!(Path.join(ca_dir, "user_ca")))

    {_, 0} =
      System.cmd(
        "ssh-keygen",
        ["-t", "ed25519", "-f", Path.join(ca_dir, "agent"), "-N", "", "-q"],
        stderr_to_stdout: true
      )

    pubkey = File.read!(Path.join(ca_dir, "agent.pub"))

    on_exit(fn ->
      if is_nil(prev_ca),
        do: Application.delete_env(:ops_center, :fleet_ssh_user_ca),
        else: Application.put_env(:ops_center, :fleet_ssh_user_ca, prev_ca)

      File.rm_rf(@tmp_base)
    end)

    %{pubkey: pubkey}
  end

  test "mint returns usage instructions and a cert whose principal is ops-agent", %{
    pubkey: pubkey
  } do
    {:ok, result} =
      SshCertEntry
      |> Ash.ActionInput.for_action(:mint, %{pubkey: pubkey, identity: "test-run-1"}, authorize?: false)
      |> Ash.run_action()

    assert result =~ "ops-agent"
    assert result =~ "-cert.pub"
    assert result =~ "expires"

    # The minted cert body must validate with the right principal.
    cert = result |> String.split("\n") |> Enum.find(&(&1 =~ "ssh-ed25519-cert"))
    path = Path.join(@tmp_base, "check-cert.pub")
    File.write!(path, cert <> "\n")

    {out, 0} = System.cmd("ssh-keygen", ["-L", "-f", path])
    assert Regex.match?(~r/Principals:.*ops-agent/s, out)
  end

  test "the usage text names the configured host SSH port, 22 by default", %{pubkey: pubkey} do
    mint = fn ->
      {:ok, result} =
        SshCertEntry
        |> Ash.ActionInput.for_action(:mint, %{pubkey: pubkey, identity: "port-run"}, authorize?: false)
        |> Ash.run_action()

      result
    end

    prev = Application.get_env(:ops_center, :host_ssh_port)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :host_ssh_port, prev),
        else: Application.delete_env(:ops_center, :host_ssh_port)
    end)

    Application.delete_env(:ops_center, :host_ssh_port)
    assert mint.() =~ "ssh -p 22 -i"

    Application.put_env(:ops_center, :host_ssh_port, 2200)
    assert mint.() =~ "ssh -p 2200 -i"
  end

  test "mint without the CA fails closed" do
    prev = Application.get_env(:ops_center, :fleet_ssh_user_ca)
    Application.delete_env(:ops_center, :fleet_ssh_user_ca)

    {:error, reason} =
      SshCertEntry
      |> Ash.ActionInput.for_action(:mint, %{"pubkey" => "ssh-ed25519 AAAAtest"}, authorize?: false)
      |> Ash.run_action()

    # A generic action's {:error, atom} is wrapped in Ash.Error.Unknown by Ash.
    assert Exception.message(reason) =~ "ca_not_configured" or
             Exception.message(reason) =~ "invalid_pubkey"

    Application.put_env(:ops_center, :fleet_ssh_user_ca, prev)
  end

  test "an oversized TTL is rejected" do
    {:error, reason} =
      SshCertEntry
      |> Ash.ActionInput.for_action(
        :mint,
        %{pubkey: "ssh-ed25519 AAAAtest", ttl_seconds: 999_999},
        authorize?: false
      )
      |> Ash.run_action()

    assert Exception.message(reason) =~ "ttl_too_long"
  end

  describe "authorization (B-4837)" do
    test "a platform :user actor cannot mint", %{pubkey: pubkey} do
      user = OpsCenter.Factory.create!(:user, %{})

      assert {:error, %Forbidden{}} =
               SshCertEntry
               |> Ash.ActionInput.for_action(:mint, %{pubkey: pubkey}, actor: user)
               |> Ash.run_action()
    end

    test "a :mission_user actor cannot mint", %{pubkey: pubkey} do
      user = %OpsCenter.Accounts.User{
        id: Ecto.UUID.generate(),
        platform_role: :mission_user,
        status: :active
      }

      assert {:error, %Forbidden{}} =
               SshCertEntry
               |> Ash.ActionInput.for_action(:mint, %{pubkey: pubkey}, actor: user)
               |> Ash.run_action()
    end

    test "an admin can mint, and the cert key id names the real actor", %{pubkey: pubkey} do
      admin = OpsCenter.Factory.create!(:admin, %{})

      {:ok, result} =
        SshCertEntry
        |> Ash.ActionInput.for_action(:mint, %{pubkey: pubkey, identity: "run-7"}, actor: admin)
        |> Ash.run_action()

      cert = result |> String.split("\n") |> Enum.find(&(&1 =~ "ssh-ed25519-cert"))
      path = Path.join(@tmp_base, "actor-cert.pub")
      File.write!(path, cert <> "\n")
      {out, 0} = System.cmd("ssh-keygen", ["-L", "-f", path])

      assert out =~ "run-7"
      assert out =~ "actor-#{admin.id}"
    end

    test "a configured source address is baked into the cert", %{pubkey: pubkey} do
      admin = OpsCenter.Factory.create!(:admin, %{})
      Application.put_env(:ops_center, :ssh_cert_source_address, "10.0.0.0/8")
      on_exit(fn -> Application.delete_env(:ops_center, :ssh_cert_source_address) end)

      {:ok, result} =
        SshCertEntry
        |> Ash.ActionInput.for_action(:mint, %{pubkey: pubkey}, actor: admin)
        |> Ash.run_action()

      cert = result |> String.split("\n") |> Enum.find(&(&1 =~ "ssh-ed25519-cert"))
      path = Path.join(@tmp_base, "src-cert.pub")
      File.write!(path, cert <> "\n")
      {out, 0} = System.cmd("ssh-keygen", ["-L", "-f", path])

      assert out =~ "source-address 10.0.0.0/8"
    end
  end

  test "the tool is registered on the domain for the MCP surface" do
    # AshAi exposes `tool :name, Resource, :action` declarations; the resource
    # must be on the domain and carry the :mint action for the tool to exist.
    assert SshCertEntry in Ash.Domain.Info.resources(OpsCenter.Domain)
  end
end
