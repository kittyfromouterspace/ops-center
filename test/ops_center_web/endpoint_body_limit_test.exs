defmodule OpsCenterWeb.EndpointBodyLimitTest do
  @moduledoc """
  B-70: plug 1.21.0 lowered `Plug.Parsers`' default body limit from 8 MB to
  1 MB (JSON, and multipart parts kept in memory). The endpoint set no
  `:length`, so the bump would have rejected any JSON body over 1 MB with a
  413 before routing, including a GitHub push webhook (GitHub sends up to
  25 MB). The endpoint keeps the 8 MB limit it had on plug 1.20.
  """
  use OpsCenterWeb.ConnCase, async: false

  defp json_body(bytes) do
    Jason.encode!(%{"padding" => String.duplicate("a", bytes)})
  end

  defp post_json(conn, path, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post(path, body)
  end

  test "a 2 MB JSON webhook body is parsed, not refused as too large", %{conn: conn} do
    conn = post_json(conn, "/api/webhooks/github", json_body(2_000_000))
    assert conn.status != 413
  end

  test "a JSON body over 8 MB is still refused", %{conn: conn} do
    assert_raise Plug.Parsers.RequestTooLargeError, fn ->
      post_json(conn, "/api/webhooks/github", json_body(9_000_000))
    end
  end
end
