defmodule OpsCenterWeb.ApiSocketTest do
  @moduledoc """
  B-3023: the `/api/socket` upgrade accepts exactly the credentials the
  `:api` pipeline accepts, refuses watch credentials and non-active accounts,
  isolates each user in `operator:<user_id>`, and can be force-closed via the
  socket id topic.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.ChannelTest

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Accounts.User
  alias OpsCenter.Domain.WatchDevice
  # -- credential minting helpers -------------------------------------------
  alias OpsCenter.Factory
  alias OpsCenter.Oauth2Server
  alias OpsCenterWeb.ApiSocket
  alias Phoenix.Socket.Broadcast

  @endpoint OpsCenterWeb.Endpoint

  @surfaces ["drift", "mission_control", "alerts", "incidents", "pulse", "approvals"]

  defp session_jwt(user) do
    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{email: to_string(user.email), password: "Password123!"},
        authorize?: false
      )

    Ash.Resource.get_metadata(signed_in, :token)
  end

  defp api_key(user) do
    key = ApiKey.create!(user.id, %{label: "socket-test"}, authorize?: false)
    Ash.Resource.get_metadata(key, :plaintext_api_key)
  end

  defp oauth_token(user) do
    {:ok, token, _claims} =
      AshAuthentication.Oauth2Server.Jwt.mint(
        Oauth2Server,
        sub: user.id,
        client_id: Ash.UUIDv7.generate(),
        scope: "api"
      )

    token
  end

  defp watch_token(user) do
    # -- connect ---------------------------------------------------------------
    {:ok, device} =
      WatchDevice.register(
        user.id,
        "Garmin fenix",
        DateTime.shift(DateTime.utc_now(), day: 30),
        actor: user
      )

    Ash.Resource.get_metadata(device, :plaintext_token)
  end

  defp connect_as(token) do
    Phoenix.ChannelTest.connect(ApiSocket, %{"token" => token}, connect_info: %{peer_data: %{address: {127, 0, 0, 1}}})
  end

  describe "connect" do
    test "succeeds with an AshAuthentication session JWT" do
      user = Factory.create!(:user)
      assert {:ok, socket} = connect_as(session_jwt(user))
      assert socket.assigns.user.id == user.id
      assert socket.id == "api_socket:#{user.id}"
    end

    test "succeeds with an OAuth 2.1 access token" do
      user = Factory.create!(:user)
      assert {:ok, socket} = connect_as(oauth_token(user))
      assert socket.assigns.user.id == user.id
    end

    test "succeeds with a personal API key" do
      user = Factory.create!(:user)
      assert {:ok, socket} = connect_as(api_key(user))
      assert socket.assigns.user.id == user.id
    end

    test "fails with no token" do
      assert {:error, %{reason: "unauthorized"}} =
               Phoenix.ChannelTest.connect(ApiSocket, %{}, connect_info: %{peer_data: %{address: {127, 0, 0, 1}}})
    end

    test "fails with a garbage token" do
      assert {:error, %{reason: "unauthorized"}} = connect_as("not-a-real-token")
    end

    test "fails with a watch ocw_ credential" do
      user = Factory.create!(:user)
      token = watch_token(user)
      # -- channel ---------------------------------------------------------------
      assert String.starts_with?(token, "ocw_")
      assert {:error, %{reason: "unauthorized"}} = connect_as(token)
    end

    test "fails with a token for a deactivated user" do
      user = Factory.create!(:user)
      token = session_jwt(user)

      user
      |> Ash.Changeset.for_update(:reject_user, %{}, authorize?: false)
      |> Ash.update!()

      assert {:error, %{reason: "unauthorized"}} = connect_as(token)
    end
  end

  describe "operator channel" do
    test "a user can join only their own operator topic and gets the join reply" do
      user = Factory.create!(:user)
      {:ok, socket} = connect_as(api_key(user))

      assert {:ok, reply, _joined} =
               subscribe_and_join(socket, "operator:#{user.id}", %{})

      # -- force-disconnect ------------------------------------------------------

      surfaces = reply[:surfaces] || reply["surfaces"]
      server_time = reply[:server_time] || reply["server_time"]
      assert @surfaces == surfaces
      assert {:ok, _dt, 0} = DateTime.from_iso8601(server_time)
    end

    test "joining another user's operator topic is refused" do
      user = Factory.create!(:user)
      other = Factory.create!(:user)
      {:ok, socket} = connect_as(api_key(user))

      assert {:error, %{reason: "unauthorized"}} =
               subscribe_and_join(socket, "operator:#{other.id}", %{})
    end
  end

  describe "id/1 and revocation broadcasts" do
    test "id/1 is the disconnect topic and a broadcast on it is delivered" do
      user = Factory.create!(:user)
      {:ok, socket} = connect_as(api_key(user))
      topic = "api_socket:#{user.id}"
      assert ApiSocket.id(socket) == topic

      @endpoint.subscribe(topic)
      @endpoint.broadcast(topic, "disconnect", %{})

      assert_receive %Broadcast{
        topic: ^topic,
        event: "disconnect",
        payload: %{}
      }
    end

    test "revoking the API key broadcasts a disconnect on the socket id" do
      user = Factory.create!(:user)
      key = ApiKey.create!(user.id, %{label: "live"}, authorize?: false)
      token = Ash.Resource.get_metadata(key, :plaintext_api_key)
      {:ok, socket} = connect_as(token)

      @endpoint.subscribe(ApiSocket.id(socket))

      key
      |> Ash.Changeset.for_update(:revoke, %{}, authorize?: false)
      |> Ash.update!()

      assert_receive %Broadcast{event: "disconnect", payload: %{}}
    end

    test "deactivating the user broadcasts a disconnect on the socket id" do
      user = Factory.create!(:user)
      {:ok, socket} = connect_as(session_jwt(user))
      @endpoint.subscribe(ApiSocket.id(socket))

      user
      |> Ash.Changeset.for_update(:reject_user, %{}, authorize?: false)
      |> Ash.update!()

      assert_receive %Broadcast{event: "disconnect", payload: %{}}
    end

    test "revoking an OAuth refresh token broadcasts a disconnect on the socket id" do
      user = Factory.create!(:user)
      {:ok, socket} = connect_as(oauth_token(user))
      @endpoint.subscribe(ApiSocket.id(socket))

      refresh =
        Ash.Seed.seed!(OpsCenter.Accounts.OauthRefreshToken, %{
          token_hash: "socket-test-#{System.unique_integer([:positive])}",
          client_id: Ash.UUIDv7.generate(),
          user_id: user.id,
          scope: "api",
          resource_uri: "http://localhost:4002/api/v1",
          expires_at: DateTime.shift(DateTime.utc_now(), hour: 1),
          chain_id: Ash.UUIDv7.generate()
        })

      refresh
      |> Ash.Changeset.for_update(:revoke, %{}, authorize?: false)
      |> Ash.update!()

      assert_receive %Broadcast{event: "disconnect", payload: %{}}
    end
  end
end
