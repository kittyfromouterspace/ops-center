defmodule OpsCenter.Release.BootstrapTest do
  @moduledoc """
  First-install commands run from a release (`bin/ops_center rpc ...`), where
  Mix is not available: create the first admin, register the fleet's hosts.
  Both are idempotent so a re-run during a bring-up cannot break anything.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Accounts.User
  alias OpsCenter.Domain.Server
  alias OpsCenter.Release.Bootstrap

  require Ash.Query

  defp user(email) do
    User |> Ash.Query.filter(email == ^email) |> Ash.read_one!(authorize?: false)
  end

  describe "create_admin/2" do
    test "creates an active platform admin and returns a generated password once" do
      assert {:ok, %{email: email}, password} = Bootstrap.create_admin("first@example.com")
      assert to_string(email) == "first@example.com"
      assert is_binary(password) and byte_size(password) >= 24

      u = user("first@example.com")
      assert u.platform_role == :admin
      assert u.status == :active
    end

    test "uses a given password instead of generating one" do
      assert {:ok, _user, nil} =
               Bootstrap.create_admin("given@example.com",
                 password: "correct horse battery staple"
               )

      assert {:ok, [_signed_in]} =
               User
               |> Ash.Query.for_read(:sign_in_with_password, %{
                 email: "given@example.com",
                 password: "correct horse battery staple"
               })
               |> Ash.read(authorize?: false)
    end

    test "is idempotent: an existing user is promoted, its password left alone" do
      {:ok, _, _} = Bootstrap.create_admin("again@example.com", password: "first password value")
      assert {:ok, _user, nil} = Bootstrap.create_admin("again@example.com")
      assert user("again@example.com").platform_role == :admin
    end
  end

  describe "register_server/2" do
    test "creates a fusebox-backed server with its mesh address from Topology" do
      assert {:ok, server} = Bootstrap.register_server("server1", ip_address: "192.0.2.10")
      assert server.name == "server1"
      assert server.host_type == :server
      assert server.status == :online
      assert server.ip_address == "192.0.2.10"
      assert server.wireguard_ip == OpsCenter.Topology.wireguard_ip("server1")
    end

    test "a voter is registered as a :vm host (no fusebox) but keeps its mesh address" do
      assert {:ok, server} =
               Bootstrap.register_server("server3", ip_address: "192.0.2.30", host_type: :vm)

      assert server.host_type == :vm
      assert server.wireguard_ip == OpsCenter.Topology.wireguard_ip("server3")
    end

    test "keeps the status an operator set" do
      {:ok, server} = Bootstrap.register_server("server2", ip_address: "192.0.2.20")
      {:ok, _} = Server.update(server, %{status: :maintenance}, authorize?: false)

      assert {:ok, server} = Bootstrap.register_server("server2", ip_address: "192.0.2.21")
      assert server.status == :maintenance
    end

    test "is idempotent: a second call updates the address instead of failing" do
      {:ok, _} = Bootstrap.register_server("server2", ip_address: "192.0.2.20")
      assert {:ok, server} = Bootstrap.register_server("server2", ip_address: "192.0.2.21")
      assert server.ip_address == "192.0.2.21"

      assert [_one] =
               Server |> Ash.Query.filter(name == "server2") |> Ash.read!(authorize?: false)
    end
  end
end
