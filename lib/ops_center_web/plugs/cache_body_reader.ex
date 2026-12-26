defmodule OpsCenterWeb.Plugs.CacheBodyReader do
  @moduledoc """
  Custom body reader that caches the raw request body in conn.private[:raw_body].
  Used for webhook signature verification where the exact raw bytes are needed.

  A body over the parser's `:length` comes back from `Plug.Conn.read_body/2` as
  `{:more, partial, conn}`; it is passed through unchanged so `Plug.Parsers`
  answers 413 (`RequestTooLargeError`) instead of crashing with a MatchError
  (B-70). Read errors are passed through the same way.
  """

  def read_body(conn, opts) do
    case Plug.Conn.read_body(conn, opts) do
      {:ok, body, conn} -> {:ok, body, Plug.Conn.put_private(conn, :raw_body, body)}
      other -> other
    end
  end
end
