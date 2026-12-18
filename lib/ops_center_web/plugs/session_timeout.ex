defmodule OpsCenterWeb.Plugs.SessionTimeout do
  @moduledoc """
  Expires sessions after a period of inactivity.
  Stores a last-activity timestamp in the session and clears the session
  if the user has been inactive for longer than the configured timeout.
  """
  import Plug.Conn

  @default_timeout_seconds 3600

  def init(opts), do: opts

  def call(conn, opts) do
    timeout = Keyword.get(opts, :timeout_seconds, @default_timeout_seconds)
    now = System.system_time(:second)

    case get_session(conn, :last_activity) do
      nil ->
        put_session(conn, :last_activity, now)

      last_activity when now - last_activity > timeout ->
        conn
        |> configure_session(drop: true)
        |> Phoenix.Controller.put_flash(:error, "Session expired due to inactivity")
        |> Phoenix.Controller.redirect(to: "/sign-in")
        |> halt()

      _recent ->
        put_session(conn, :last_activity, now)
    end
  end
end
