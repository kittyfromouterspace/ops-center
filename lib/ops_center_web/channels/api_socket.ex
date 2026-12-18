defmodule OpsCenterWeb.ApiSocket do
  @moduledoc """
  B-3023: the authenticated API socket.

  The mobile/React-Native client cannot reliably set arbitrary headers on
  both platforms, so the credential is passed as a `token` connect param.
  Authentication is delegated entirely to `OpsCenterWeb.ApiAuth`, i.e. the
  identical plug chain the `/api` pipeline uses — a session JWT, an OAuth 2.1
  access token, or a personal API key. Watch (`ocw_`) credentials are a
  separate class and are not accepted here.

  This socket carries invalidation events only (B-3024). No data payloads.
  """
  use Phoenix.Socket

  alias OpsCenter.Accounts.User
  alias OpsCenterWeb.ApiAuth
  alias OpsCenterWeb.Plugs.RateLimit

  # B-3023 ships the empty operator channel. The change events land in B-3024.
  channel "operator:*", OpsCenterWeb.OperatorChannel

  @impl true
  def connect(params, socket, connect_info) do
    token = params["token"] || params[:token]

    with false <- rate_limited?(connect_info),
         {:ok, %User{} = user} <- ApiAuth.authenticate_token(token) do
      {:ok, assign(socket, :user, user)}
    else
      true ->
        {:error, %{reason: "too_many_requests"}}

      :error ->
        {:error, %{reason: "unauthorized"}}
    end
  end

  @impl true
  def id(%Phoenix.Socket{} = socket) do
    case socket.assigns[:user] do
      %User{id: user_id} -> socket_id(user_id)
      _ -> nil
    end
  end

  def id(_socket), do: nil

  @doc "The PubSub topic that identifies every API socket belonging to a user."
  def socket_id(user_id), do: "api_socket:#{user_id}"

  @doc """
  Force-close every live API socket belonging to a user.

  Phoenix.Socket stops on a `disconnect` broadcast to its own id topic
  (`Phoenix.Socket.__info__/2`), which also terminates that socket's channels.
  Called by the credential-revocation and account-rejection hooks.
  """
  def disconnect_user(user_id) when not is_nil(user_id) do
    OpsCenterWeb.Endpoint.broadcast(socket_id(user_id), "disconnect", %{})
  end

  def disconnect_user(_user_id), do: :ok

  # Connect upgrades get their own `:socket` bucket (never `:api`), so a
  # burst of reconnects cannot eat the API's request budget.
  defp rate_limited?(connect_info) do
    not RateLimit.allow?(:socket, peer_ip(connect_info), 60, 60_000)
  end

  # HAProxy runs with `option forwardfor`, so peer_data.address is the proxy,
  # not the operator. Prefer the forwarded header (as the HTTP RemoteIp plug
  # does) and only fall back to the transport address when there is none.
  defp peer_ip(connect_info) do
    forwarded =
      connect_info
      |> Map.get(:x_headers, [])
      |> Enum.find_value(fn
        {"x-forwarded-for", value} -> value
        {"X-Forwarded-For", value} -> value
        _ -> nil
      end)

    cond do
      is_binary(forwarded) and forwarded != "" ->
        forwarded |> String.split(",") |> hd() |> String.trim()

      is_map(connect_info[:peer_data]) and is_tuple(connect_info[:peer_data][:address]) ->
        connect_info[:peer_data][:address] |> :inet.ntoa() |> to_string()

      true ->
        "unknown"
    end
  end
end
