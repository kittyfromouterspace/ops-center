defmodule OpsCenter.WatchTest do
  @moduledoc """
  B-3014: pairing is bounded and single use; watch tokens authenticate only
  when active, unexpired and unrevoked.
  """
  use OpsCenter.DataCase, async: false

  import Ecto.Query

  alias OpsCenter.Domain.WatchDevice
  alias OpsCenter.Factory
  alias OpsCenter.Repo
  alias OpsCenter.Watch

  defp expire_pairing!(pairing_id) do
    Repo.update_all(
      from(p in "watch_pairings", where: fragment("id::text = ?", ^pairing_id)),
      set: [expires_at: DateTime.shift(DateTime.utc_now(), second: -1)]
    )
  end

  test "start -> approve -> poll delivers the token exactly once" do
    admin = Factory.create!(:admin)

    assert {:ok, pairing} = Watch.start_pairing()
    assert pairing.code =~ ~r/^[0-9A-Z]{4}-[0-9A-Z]{4}$/
    assert String.starts_with?(pairing.poll_token, "ocp_")
    assert pairing.expires_in_seconds == 300

    assert {:ok, device} = Watch.approve_pairing(pairing.code, admin, "Garmin fenix 8 Pro")
    assert device.user_id == admin.id
    assert device.label == "Garmin fenix 8 Pro"
    refute device.revoked_at

    assert {:ok, %{status: :approved} = first} = Watch.poll_pairing(pairing.poll_token)
    assert String.starts_with?(first.token, "ocw_")
    assert first.expires_at

    assert {:ok, %{status: :consumed}} = Watch.poll_pairing(pairing.poll_token)
  end

  test "polling before approval is pending, not an error" do
    assert {:ok, pairing} = Watch.start_pairing()
    assert {:ok, %{status: :pending}} = Watch.poll_pairing(pairing.poll_token)
  end

  test "poll statuses carry the pairing id for long-poll subscriptions" do
    admin = Factory.create!(:admin)
    assert {:ok, pairing} = Watch.start_pairing()

    assert {:ok, %{status: :pending, pairing_id: id}} = Watch.poll_pairing(pairing.poll_token)
    assert id == pairing.pairing_id
    assert {:ok, %{status: :not_found, pairing_id: nil}} = Watch.poll_pairing("nope")

    assert {:ok, _} = Watch.approve_pairing(pairing.code, admin, nil)

    assert {:ok, %{status: :approved, pairing_id: ^id}} = Watch.poll_pairing(pairing.poll_token)
    assert {:ok, %{status: :consumed, pairing_id: ^id}} = Watch.poll_pairing(pairing.poll_token)
  end

  test "an expired code cannot be approved" do
    assert {:ok, pairing} = Watch.start_pairing()
    expire_pairing!(pairing.pairing_id)
    admin = Factory.create!(:admin)

    assert {:error, :not_found} = Watch.approve_pairing(pairing.code, admin, nil)
  end

  test "a code is single use" do
    admin = Factory.create!(:admin)
    assert {:ok, pairing} = Watch.start_pairing()

    assert {:ok, _} = Watch.approve_pairing(pairing.code, admin, nil)
    assert {:error, :not_found} = Watch.approve_pairing(pairing.code, admin, nil)
  end

  test "a token authenticates its device and owner" do
    admin = Factory.create!(:admin)
    expires_at = DateTime.shift(DateTime.utc_now(), day: 30)

    {:ok, device} =
      WatchDevice.register(admin.id, "watch", expires_at, actor: admin)

    token = Ash.Resource.get_metadata(device, :plaintext_token)

    assert {:ok, found, user} = Watch.authenticate(token)
    assert found.id == device.id
    assert user.id == admin.id
    assert found.token_prefix == String.slice(token, 0, 12)
  end

  test "a revoked or expired token is refused" do
    admin = Factory.create!(:admin)
    expires_at = DateTime.shift(DateTime.utc_now(), day: 30)

    {:ok, device} = WatchDevice.register(admin.id, "watch", expires_at, actor: admin)
    token = Ash.Resource.get_metadata(device, :plaintext_token)

    {:ok, _} = WatchDevice.revoke(device, %{}, actor: admin)
    assert {:error, :unauthorized} = Watch.authenticate(token)

    {:ok, expired} =
      WatchDevice.register(admin.id, "old", DateTime.shift(DateTime.utc_now(), day: -1), actor: admin)

    assert {:error, :unauthorized} =
             Watch.authenticate(Ash.Resource.get_metadata(expired, :plaintext_token))
  end

  test "a non-watch credential never resolves" do
    assert {:error, :unauthorized} = Watch.authenticate("opscenter_abcdef")
    assert {:error, :unauthorized} = Watch.authenticate(nil)
  end
end
