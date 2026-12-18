defmodule OpsCenterWeb.Plugs.WatchAuth do
  @moduledoc """
  B-3014: authenticate a Garmin watch on the `:watch_api` pipeline.

  Only `ocw_` bearer tokens are accepted. This is deliberately not wired into
  `:api`, so a watch credential can never read the general API even if its
  scope is later widened by accident. Every failure is the same 401 — a lost
  watch should not be able to distinguish "expired", "revoked" and "never
  existed".
  """
  import Plug.Conn

  alias OpsCenter.Watch

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, device, user} <- Watch.authenticate(token) do
      conn
      |> assign(:current_user, user)
      |> assign(:watch_device, device)
    else
      _ -> unauthorized(conn)
    end
  end

  defp unauthorized(conn) do
    conn
    |> put_status(:unauthorized)
    |> Phoenix.Controller.json(%{"error" => "watch credential required or no longer valid"})
    |> halt()
  end
end
