defmodule OpsCenter.Accounts.AccessRevocation do
  @moduledoc """
  B-5399: ends everything an account can do when it is deactivated or
  rejected.

    * API keys are revoked (B-1458), and the API sockets closed (B-3023);
    * every stored token of the user is revoked: browser sessions, and any
      password reset, invitation or magic link still in a mailbox;
    * OAuth refresh tokens are revoked, so no new access token is minted;
    * pages the user has open are told to close (`subscribe/1`, handled by
      `OpsCenterWeb.LiveUserAuth`).

  The account status is checked as well wherever a credential is used
  (`LiveUserAuth`, `RequireApiAuth`, `AuthController`); this module removes
  the credentials themselves.
  """
  alias AshAuthentication.TokenResource.Info, as: TokenInfo
  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Accounts.OauthRefreshToken
  alias OpsCenter.Accounts.Token
  alias OpsCenter.Accounts.User

  require Ash.Query

  @doc "The PubSub topic on which a user's open pages hear that access ended."
  def topic(user_id), do: "user_access:#{user_id}"

  @doc "Subscribes the calling process to `topic/1`."
  def subscribe(user_id), do: Phoenix.PubSub.subscribe(OpsCenter.PubSub, topic(user_id))

  @doc "Revokes every credential of `user` and closes their open pages and sockets."
  @spec revoke_all(User.t()) :: :ok | {:error, term()}
  def revoke_all(%User{} = user) do
    with :ok <- revoke_api_keys(user),
         :ok <- revoke_tokens(user),
         :ok <- revoke_refresh_tokens(user) do
      OpsCenterWeb.ApiSocket.disconnect_user(user.id)
      Phoenix.PubSub.broadcast(OpsCenter.PubSub, topic(user.id), {:user_access_revoked, user.id})
      :ok
    end
  end

  defp revoke_api_keys(user) do
    ApiKey
    |> Ash.Query.filter(is_nil(revoked_at) and user_id == ^user.id)
    |> Ash.bulk_update(:revoke, %{}, authorize?: false, return_errors?: true)
    |> result()
  end

  defp revoke_tokens(user) do
    {:ok, action} = TokenInfo.token_revocation_revoke_all_stored_for_subject_action_name(Token)

    Token
    |> Ash.bulk_update(action, %{subject: AshAuthentication.user_to_subject(user)},
      strategy: [:atomic, :atomic_batches, :stream],
      return_errors?: true,
      context: %{private: %{ash_authentication?: true}}
    )
    |> result()
  end

  defp revoke_refresh_tokens(user) do
    OauthRefreshToken
    |> Ash.Query.filter(is_nil(revoked_at) and user_id == ^user.id)
    |> Ash.bulk_update(:revoke, %{},
      authorize?: false,
      return_errors?: true,
      strategy: [:atomic, :atomic_batches, :stream]
    )
    |> result()
  end

  defp result(%Ash.BulkResult{status: :success}), do: :ok
  defp result(%Ash.BulkResult{errors: errors}), do: {:error, errors}
end
