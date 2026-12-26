defmodule OpsCenter.Accounts.User.Senders.SendInvitationEmail do
  @moduledoc """
  Sends an invitation: a link on which a new operator chooses a password
  (B-5405). The token is a password reset token.
  """

  use OpsCenterWeb, :verified_routes

  alias OpsCenter.Accounts.User.Senders.AuthEmail

  @spec send(map(), String.t(), keyword()) :: :ok | {:error, :delivery_failed}
  def send(user, token, opts) do
    url = url(~p"/password-reset/#{token}")

    user.email
    |> to_string()
    |> AuthEmail.build("invitation", %{action_url: url, valid_for: valid_for(opts[:strategy])})
    |> AuthEmail.deliver("invitation")
  end

  # The reset token lifetime as the strategy declares it: `{3, :days}`, or a
  # number of hours.
  defp valid_for(%{resettable: %{token_lifetime: {n, unit}}}), do: "#{n} #{unit}"

  defp valid_for(%{resettable: %{token_lifetime: hours}}) when is_integer(hours), do: "#{hours} hours"

  defp valid_for(_), do: "a limited time"
end
