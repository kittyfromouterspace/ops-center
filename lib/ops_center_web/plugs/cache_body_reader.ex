defmodule OpsCenterWeb.Plugs.CacheBodyReader do
  @moduledoc """
  Custom body reader that caches the raw request body in conn.private[:raw_body].
  Used for webhook signature verification where the exact raw bytes are needed.
  """

  def read_body(conn, opts) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, opts)
    conn = Plug.Conn.put_private(conn, :raw_body, body)
    {:ok, body, conn}
  end
end
