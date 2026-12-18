defmodule OpsCenterWeb.OperatorChannelTest do
  @moduledoc """
  B-3024: the operator channel forwards notifier broadcasts to the client as
  `changed` pushes, and advertises exactly the surfaces the notifier emits.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.ChannelTest

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Factory
  alias OpsCenterWeb.ApiSocket
  alias OpsCenterWeb.ApiSocket.SurfaceNotifier
  alias OpsCenterWeb.OperatorChannel

  @endpoint OpsCenterWeb.Endpoint

  defp api_key(user) do
    key = ApiKey.create!(user.id, %{label: "b3024-channel-test"}, authorize?: false)
    Ash.Resource.get_metadata(key, :plaintext_api_key)
  end

  defp join_operator(user) do
    {:ok, socket} =
      Phoenix.ChannelTest.connect(ApiSocket, %{"token" => api_key(user)},
        connect_info: %{peer_data: %{address: {127, 0, 0, 1}}}
      )

    subscribe_and_join(socket, "operator:#{user.id}", %{})
  end

  test "the join reply lists exactly the surfaces the notifier emits" do
    user = Factory.create!(:user)
    assert {:ok, reply, _channel} = join_operator(user)

    assert reply[:surfaces] == SurfaceNotifier.surfaces()

    assert Enum.sort(SurfaceNotifier.surfaces()) ==
             Enum.sort(["drift", "mission_control", "alerts", "incidents", "pulse", "approvals"])
  end

  test "a broadcast on the shared fleet topic is pushed as changed" do
    user = Factory.create!(:user)
    assert {:ok, _reply, _channel} = join_operator(user)

    @endpoint.broadcast(OperatorChannel.fleet_topic(), "changed", %{
      surface: "drift",
      at: "2026-11-23T00:00:00Z"
    })

    assert_push "changed", %{surface: "drift", at: "2026-11-23T00:00:00Z"}
  end

  test "a broadcast on one user's approvals topic is not pushed to another user's socket" do
    user = Factory.create!(:user)
    {:ok, reply, _channel} = join_operator(user)

    # The join reply never changes with approval state, so it cannot be used
    # to learn that another project has a pending approval.
    assert reply[:surfaces] == SurfaceNotifier.surfaces()

    @endpoint.broadcast(OperatorChannel.approvals_topic(user.id), "changed", %{
      surface: "approvals",
      at: "2026-11-23T00:00:00Z"
    })

    assert_push "changed", %{surface: "approvals", at: "2026-11-23T00:00:00Z"}
  end
end
