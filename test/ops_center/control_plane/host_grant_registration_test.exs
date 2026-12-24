defmodule OpsCenter.ControlPlane.HostGrantRegistrationTest do
  @moduledoc """
  B-39: a host's grant is registered from the SHA-256 of its token. OpsCenter
  never holds the plaintext; the deployment's secret store does.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.Factory

  defp token, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  setup do
    server = Factory.create!(:server, %{name: "hg-#{System.unique_integer([:positive])}"})
    %{server: server}
  end

  test "registers a host_observation grant bound to the server", %{server: server} do
    t = token()

    assert {:ok, grant} =
             CapabilityGrants.register_host_observation(
               server.name,
               CapabilityGrants.hash_token(t)
             )

    assert grant.grant_type == :host_observation
    assert grant.server_name == server.name
    assert grant.subject == "host:#{server.name}"
    assert {:ok, verified} = CapabilityGrants.verify(t)
    assert verified.id == grant.id
  end

  test "the same hash again changes nothing", %{server: server} do
    hash = CapabilityGrants.hash_token(token())
    {:ok, a} = CapabilityGrants.register_host_observation(server.name, hash)
    {:ok, b} = CapabilityGrants.register_host_observation(server.name, hash)
    assert a.id == b.id
    assert a.rotation_generation == b.rotation_generation
  end

  test "a new hash re-keys the seat: the old token stops working", %{server: server} do
    old = token()
    new = token()

    {:ok, a} =
      CapabilityGrants.register_host_observation(server.name, CapabilityGrants.hash_token(old))

    {:ok, b} =
      CapabilityGrants.register_host_observation(server.name, CapabilityGrants.hash_token(new))

    assert a.id == b.id
    assert {:error, :not_found} = CapabilityGrants.verify(old)
    assert {:ok, _} = CapabilityGrants.verify(new)
  end

  test "a malformed hash or an unknown server is refused", %{server: server} do
    assert {:error, :invalid_hash} =
             CapabilityGrants.register_host_observation(server.name, "abc")

    assert {:error, :invalid_hash} =
             CapabilityGrants.register_host_observation(server.name, String.duplicate("G", 64))

    assert {:error, :unknown_server} =
             CapabilityGrants.register_host_observation(
               "no-such-server",
               CapabilityGrants.hash_token(token())
             )
  end

  describe "register_host_grant (MCP, admin)" do
    alias OpsCenter.Domain.FleetControl

    defp run(params, actor) do
      FleetControl
      |> Ash.ActionInput.for_action(:register_host_grant, params, actor: actor, authorize?: true)
      |> Ash.run_action()
    end

    test "an admin seats a host grant; the message names the server", %{server: server} do
      hash = CapabilityGrants.hash_token(token())
      assert {:ok, msg} = run(%{server: server.name, token_sha256: hash}, Factory.create!(:admin))
      assert msg =~ server.name
      refute msg =~ hash
    end

    test "a non-admin is refused", %{server: server} do
      hash = CapabilityGrants.hash_token(token())

      assert {:error, %Ash.Error.Forbidden{}} =
               run(%{server: server.name, token_sha256: hash}, Factory.create!(:user))
    end

    test "a token passed instead of its hash is refused", %{server: server} do
      assert {:error, error} =
               run(%{server: server.name, token_sha256: token()}, Factory.create!(:admin))

      assert Exception.message(error) =~ "64 lowercase hex"
    end
  end
end
