defmodule OpsCenterWeb.StepUp do
  @moduledoc """
  B-5106: step-up TOTP for the most sensitive actions.

  TOTP is otherwise checked once per session. Code acting as the user (for
  example a script on a same-origin add-on page driving an ops center
  window, docs/addon-mounts-security.md) could then change secrets, roles,
  keys and add-ons with no prompt. A guarded event runs only when the user
  confirmed a TOTP code within the last `:step_up_window_s` seconds (600 by
  default). Otherwise:

    * TOTP enabled: the event does not run. It is kept, with its params, in
      the LiveView process, and the page shows a prompt for a code
      (`OpsCenterWeb.StepUpPrompt`, rendered by the app layout). A correct
      code runs the kept event once; cancel drops it (B-5393). The params
      never go back to the browser, and nothing the user typed is lost;
    * no TOTP: the event does not run; the user is sent to /security to set
      it up (owner decision 2026-12-21: no password fallback).

  The confirmation time comes from `totp_verified_at` in the session (unix
  seconds, written only by `TotpController.create` at sign-in) when the page
  mounts, and from a code confirmed on the page afterwards. A LiveView cannot
  write the session, so a confirmation on one page does not carry to the
  next: that page asks again once the sign-in confirmation is too old.

  The hook owns two event names on guarded LiveViews: `step_up_confirm` and
  `step_up_cancel`.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3, put_private: 3, redirect: 2]

  alias OpsCenter.Accounts.SecondFactor
  alias OpsCenterWeb.MissionLive
  alias OpsCenterWeb.MissionsLive
  alias OpsCenterWeb.SecretsLive
  alias OpsCenterWeb.SecurityLive
  alias OpsCenterWeb.SettingsLive
  alias OpsCenterWeb.UsersLive

  @guarded %{
    SecretsLive => ~w(save_secret toggle_secret delete_secret save_binding toggle_binding delete_binding resolve_secrets),
    UsersLive => ~w(create_user resend_invitation approve_user reject_user deactivate_user set_role),
    SettingsLive => ~w(revoke_fleet_key disconnect_github remove_github_app save_addon toggle_addon delete_addon),
    SecurityLive => ~w(create_api_key),
    # B-30: where a project is built from decides which code gets its secrets.
    MissionLive => ~w(confirm_repo),
    # B-5395: adding a mission names the repository whose code will run.
    MissionsLive => ~w(create_mission)
  }

  @doc "The guarded events, per LiveView."
  def guarded, do: @guarded

  def on_mount(:default, _params, session, socket) do
    case Map.get(@guarded, socket.view) do
      nil ->
        {:cont, socket}

      events ->
        {:cont,
         socket
         |> assign(:step_up, nil)
         |> put_state(%{verified_at: Map.get(session, "totp_verified_at"), pending: nil})
         |> attach_hook(:step_up, :handle_event, &handle_event(&1, &2, &3, events))}
    end
  end

  @doc """
  Records that the user confirmed a TOTP code on this page just now. For a
  LiveView that checks a code itself (setting up 2FA on /security).
  """
  def confirmed(socket) do
    case socket.private[:step_up] do
      %{} = state -> put_state(socket, %{state | verified_at: System.os_time(:second)})
      _ -> socket
    end
  end

  defp handle_event("step_up_confirm", params, socket, _events), do: confirm(socket, params["code"])

  defp handle_event("step_up_cancel", _params, socket, _events), do: {:halt, close(socket)}

  defp handle_event(event, params, socket, events) do
    if event in events, do: check(socket, event, params), else: {:cont, socket}
  end

  defp check(socket, event, params) do
    user = socket.assigns[:current_user]
    state = socket.private.step_up

    cond do
      !(user && user.totp_enabled) ->
        socket = put_flash(socket, :error, "Set up two-factor authentication to do this.")

        # On /security the setup is on this page: stay, and keep what is typed.
        if socket.view == SecurityLive,
          do: {:halt, socket},
          else: {:halt, redirect(socket, to: "/security")}

      fresh?(state.verified_at) ->
        {:cont, socket}

      true ->
        {:halt,
         socket
         |> put_state(%{state | pending: {event, params}})
         |> assign(:step_up, %{error: nil})}
    end
  end

  defp confirm(socket, code) do
    case socket.private.step_up do
      %{pending: nil} ->
        {:halt, close(socket)}

      %{pending: {event, params}} = state ->
        case SecondFactor.verify(socket.assigns.current_user, {:any, to_string(code)}) do
          :ok ->
            socket
            |> put_state(%{state | verified_at: System.os_time(:second), pending: nil})
            |> assign(:step_up, nil)
            |> run(event, params)

          refused ->
            {:halt, assign(socket, :step_up, %{error: SecondFactor.message(refused)})}
        end
    end
  end

  # The kept event goes to the LiveView's own handler, as if it had just
  # arrived.
  defp run(socket, event, params) do
    case socket.view.handle_event(event, params, socket) do
      {:noreply, socket} -> {:halt, socket}
      {:reply, reply, socket} -> {:halt, reply, socket}
    end
  end

  defp close(socket) do
    socket
    |> put_state(%{socket.private.step_up | pending: nil})
    |> assign(:step_up, nil)
  end

  defp put_state(socket, state), do: put_private(socket, :step_up, state)

  @doc "Whether a confirmation at `verified_at` (unix seconds) is still fresh."
  def fresh?(verified_at) when is_integer(verified_at) do
    System.os_time(:second) - verified_at <= window()
  end

  def fresh?(_), do: false

  defp window, do: Application.get_env(:ops_center, :step_up_window_s, 600)

  @doc """
  `path` if it is a local path ("/x", never "//host", "/\\\\host" or a
  scheme), else nil.
  """
  def safe_return_to(path) when is_binary(path) and byte_size(path) <= 500 do
    if path =~ ~r{\A/(?![/\\])[^\s\\]*\z}, do: path
  end

  def safe_return_to(_), do: nil
end
