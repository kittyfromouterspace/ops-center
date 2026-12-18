defmodule OpsCenter.Domain.PushDeviceTest do
  @moduledoc """
  B-160: PushDevice resource behaviours — ownership policies (mirror ApiKey),
  the cross-account token-claim refusal, idempotent re-registration, and the
  soft-revoke the dead-token pruner leans on.
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Invalid
  alias OpsCenter.Domain.PushDevice
  alias OpsCenter.Factory

  require Ash.Query

  defp register!(user, token, attrs \\ %{}) do
    PushDevice
    |> Ash.Changeset.for_create(
      :register,
      Map.merge(
        %{expo_push_token: token, platform: :android, label: nil, user_id: user.id},
        Map.new(attrs)
      ),
      actor: user
    )
    |> Ash.create!()
  end

  defp register(user, token, attrs \\ %{}) do
    PushDevice
    |> Ash.Changeset.for_create(
      :register,
      Map.merge(
        %{expo_push_token: token, platform: :android, label: nil, user_id: user.id},
        Map.new(attrs)
      ),
      actor: user
    )
    |> Ash.create()
  end

  defp device_count do
    PushDevice
    |> Ash.read!(authorize?: false)
    |> length()
  end

  test "register stamps ownership, last_seen_at, and no revocation" do
    user = Factory.create!(:user)

    device = register!(user, "ExponentPushToken[own-1]")

    assert device.user_id == user.id
    assert device.platform == :android
    assert device.last_seen_at
    refute device.revoked_at
  end

  test "re-registering your own token refreshes the row instead of adding one" do
    user = Factory.create!(:user)

    first = register!(user, "ExponentPushToken[again]", label: "old phone")
    Process.sleep(1)
    second = register!(user, "ExponentPushToken[again]", label: "same phone")

    assert device_count() == 1
    assert second.id == first.id
    # The refresh path re-stamps last_seen and clears a revocation — a
    # re-register is a client saying "this install is live again".
    assert DateTime.compare(second.last_seen_at, first.last_seen_at) in [:gt, :eq]
    assert second.revoked_at == nil
  end

  test "a token claimed by another account is refused, not hijacked" do
    alice = Factory.create!(:user)
    bob = Factory.create!(:user)
    register!(alice, "ExponentPushToken[shared]", label: "alice's install")

    {:error, %Invalid{}} =
      register(bob, "ExponentPushToken[shared]")

    # Alice's row is untouched — Bob didn't take it over on the upsert path.
    [row] = Ash.read!(PushDevice, authorize?: false)
    assert row.user_id == alice.id
    assert row.label == "alice's install"
  end

  test "rejects a platform outside the one_of constraint" do
    user = Factory.create!(:user)

    {:error, %Invalid{}} =
      register(user, "ExponentPushToken[bad]", platform: :carrier_pigeon)
  end

  test "users see only their own devices; admins see all" do
    alice = Factory.create!(:user)
    bob = Factory.create!(:user)
    admin = Factory.create!(:admin)

    register!(alice, "ExponentPushToken[alice]")
    register!(bob, "ExponentPushToken[bob]")
    register!(admin, "ExponentPushToken[admin]")

    assert length(Ash.read!(PushDevice, actor: alice)) == 1
    assert length(Ash.read!(PushDevice, actor: admin)) == 3
  end

  test "a user cannot destroy another user's device; admin can" do
    alice = Factory.create!(:user)
    bob = Factory.create!(:user)
    admin = Factory.create!(:admin)
    device = register!(alice, "ExponentPushToken[destroy-me]")

    assert {:error, _forbidden} = Ash.destroy(device, actor: bob)
    assert device_count() == 1

    assert :ok = Ash.destroy(device, actor: admin)
    assert device_count() == 0
  end

  test "revoke soft-deletes: the row stays, the dispatcher's filter drops it" do
    user = Factory.create!(:user)
    device = register!(user, "ExponentPushToken[dead]")

    revoked = Ash.update!(device, action: :revoke, actor: user)
    assert revoked.revoked_at

    # Same filter the MobilePush dispatcher uses for its audience.
    live =
      PushDevice
      |> Ash.Query.filter(is_nil(revoked_at))
      |> Ash.read!(authorize?: false)

    assert live == []
    assert device_count() == 1
  end
end
