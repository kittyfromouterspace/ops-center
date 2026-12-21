defmodule OpsCenter.Domain.ReleaseChannelTest do
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.ReleaseChannel
  alias OpsCenter.Factory

  @signers ~s(releases@example namespaces="git" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFYnyNXuN2yKMbjZU3bPtMvCR6rb3o8ByOoB/3DHp/Ka\n)

  test "the platform channel starts off, in approve mode, with no signers" do
    channel = ReleaseChannel.get()
    assert channel.channel == :off
    assert channel.mode == :approve
    assert is_nil(channel.allowed_signers)
    assert ReleaseChannel.get().id == channel.id
  end

  test "the channel cannot be switched on before signers are set" do
    admin = Factory.create!(:admin, %{})
    channel = ReleaseChannel.get()

    assert {:error, %Ash.Error.Invalid{}} =
             ReleaseChannel.configure(channel, %{channel: :stable}, actor: admin)

    {:ok, channel} =
      ReleaseChannel.set_signers(channel, %{allowed_signers: @signers}, actor: admin)

    assert {:ok, %{channel: :stable}} =
             ReleaseChannel.configure(channel, %{channel: :stable}, actor: admin)
  end

  test "signers must parse; a private key is refused" do
    admin = Factory.create!(:admin, %{})
    channel = ReleaseChannel.get()

    assert {:error, _} =
             ReleaseChannel.set_signers(channel, %{allowed_signers: "nonsense"}, actor: admin)

    assert {:error, _} =
             ReleaseChannel.set_signers(
               channel,
               %{allowed_signers: "-----BEGIN OPENSSH PRIVATE KEY-----\nx\n"},
               actor: admin
             )
  end

  test "only an admin changes the channel" do
    user = Factory.create!(:user, %{})
    channel = ReleaseChannel.get()

    assert {:error, %Forbidden{}} =
             ReleaseChannel.configure(channel, %{mode: :auto}, actor: user)

    assert {:error, %Forbidden{}} =
             ReleaseChannel.set_signers(channel, %{allowed_signers: @signers}, actor: user)
  end

  test "the window must be well formed" do
    admin = Factory.create!(:admin, %{})
    channel = ReleaseChannel.get()

    assert {:error, _} = ReleaseChannel.configure(channel, %{window_days: [0]}, actor: admin)

    assert {:error, _} =
             ReleaseChannel.configure(channel, %{window_start_hour: 5, window_end_hour: 5}, actor: admin)

    assert {:ok, _} =
             ReleaseChannel.configure(
               channel,
               %{window_days: [1, 2, 3, 4, 5], window_start_hour: 2, window_end_hour: 5},
               actor: admin
             )
  end

  test "pause records why; resume clears it" do
    channel = ReleaseChannel.get()
    {:ok, paused} = ReleaseChannel.pause(channel, "v1.2.0 regressed", authorize?: false)
    assert paused.paused_reason == "v1.2.0 regressed"
    assert paused.paused_at

    {:ok, resumed} = ReleaseChannel.resume(paused, authorize?: false)
    assert is_nil(resumed.paused_at)
  end

  describe "in_window?/2" do
    test "hours are [start, end) in UTC; empty days means every day" do
      ch = %{window_days: [], window_start_hour: 2, window_end_hour: 5}
      assert ReleaseChannel.in_window?(ch, ~U[2026-12-21 02:00:00Z])
      assert ReleaseChannel.in_window?(ch, ~U[2026-12-21 04:59:00Z])
      refute ReleaseChannel.in_window?(ch, ~U[2026-12-21 05:00:00Z])
      refute ReleaseChannel.in_window?(ch, ~U[2026-12-21 01:59:00Z])
    end

    test "days are ISO weekdays" do
      # 2026-12-21 is a Monday
      ch = %{window_days: [6, 7], window_start_hour: 0, window_end_hour: 24}
      refute ReleaseChannel.in_window?(ch, ~U[2026-12-21 12:00:00Z])
      assert ReleaseChannel.in_window?(ch, ~U[2026-12-26 12:00:00Z])
    end
  end
end
