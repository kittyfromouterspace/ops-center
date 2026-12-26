defmodule OpsCenterWeb.StepUp do
  @moduledoc """
  B-5106: step-up TOTP for the most sensitive actions.

  TOTP is otherwise checked once per session. Code acting as the user (for
  example a script on a same-origin add-on page driving an ops center
  window, docs/addon-mounts-security.md) could then change secrets, roles,
  keys and add-ons with no prompt. A guarded event runs only when the user
  confirmed a TOTP code within the last `:step_up_window_s` seconds (600 by
  default). Otherwise:

    * TOTP enabled: the event does not run; the user is sent to
      `/totp-verify?step_up=1&return_to=<page>` and comes back to repeat it;
    * no TOTP: the event does not run; the user is sent to /security to set
      it up (owner decision 2026-12-21: no password fallback).

  The confirmation time is `totp_verified_at` in the session (unix seconds),
  written only by `TotpController.callback` after a verified code. A mounted
  LiveView reads it once; the step-up round trip remounts the page.
  """

  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3, redirect: 2]

  alias OpsCenterWeb.MissionLive
  alias OpsCenterWeb.SecretsLive
  alias OpsCenterWeb.SecurityLive
  alias OpsCenterWeb.SettingsLive
  alias OpsCenterWeb.UsersLive

  @guarded %{
    SecretsLive => ~w(save_secret toggle_secret delete_secret save_binding toggle_binding delete_binding resolve_secrets),
    UsersLive => ~w(create_user resend_invitation approve_user reject_user set_role),
    SettingsLive => ~w(revoke_fleet_key disconnect_github save_addon toggle_addon delete_addon),
    SecurityLive => ~w(create_api_key),
    # B-30: where a project is built from decides which code gets its secrets.
    MissionLive => ~w(confirm_repo)
  }

  @doc "The guarded events, per LiveView."
  def guarded, do: @guarded

  def on_mount(:default, _params, session, socket) do
    case Map.get(@guarded, socket.view) do
      nil ->
        {:cont, socket}

      events ->
        verified_at = Map.get(session, "totp_verified_at")

        {:cont,
         attach_hook(socket, :step_up, :handle_event, fn event, _params, socket ->
           if event in events, do: check(socket, verified_at), else: {:cont, socket}
         end)}
    end
  end

  defp check(socket, verified_at) do
    user = socket.assigns[:current_user]

    cond do
      !(user && user.totp_enabled) ->
        {:halt,
         socket
         |> put_flash(:error, "Set up two-factor authentication to do this.")
         |> redirect(to: "/security")}

      fresh?(verified_at) ->
        {:cont, socket}

      true ->
        query = URI.encode_query(%{"step_up" => "1", "return_to" => return_path(socket)})
        {:halt, redirect(socket, to: "/totp-verify?" <> query)}
    end
  end

  @doc "Whether a confirmation at `verified_at` (unix seconds) is still fresh."
  def fresh?(verified_at) when is_integer(verified_at) do
    System.os_time(:second) - verified_at <= window()
  end

  def fresh?(_), do: false

  defp window, do: Application.get_env(:ops_center, :step_up_window_s, 600)

  defp return_path(socket), do: safe_return_to(socket.assigns[:current_path]) || "/"

  @doc """
  `path` if it is a local path ("/x", never "//host", "/\\\\host" or a
  scheme), else nil.
  """
  def safe_return_to(path) when is_binary(path) and byte_size(path) <= 500 do
    if path =~ ~r{\A/(?![/\\])[^\s\\]*\z}, do: path
  end

  def safe_return_to(_), do: nil
end
