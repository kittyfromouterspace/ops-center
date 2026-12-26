defmodule OpsCenter.Accounts.User.Senders.SendPasswordResetEmail do
  @moduledoc """
  Sends a password reset email.
  """

  use AshAuthentication.Sender
  use OpsCenterWeb, :verified_routes

  alias OpsCenter.Accounts.User.Senders.AuthEmail

  @impl true
  # B-5399: a deactivated account gets no reset link.
  def send(%{status: :deactivated}, _token, _), do: :ok

  def send(user, token, _) do
    reset_url = url(~p"/password-reset/#{token}")

    user.email
    |> to_string()
    |> AuthEmail.build("password-reset", %{action_url: reset_url})
    |> AuthEmail.deliver_quietly("password-reset")
  end
end
