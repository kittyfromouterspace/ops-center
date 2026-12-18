defmodule OpsCenterWeb.CorsTest do
  @moduledoc "B-1311: the CORS allow-list is read per request, not frozen at compile time."
  use OpsCenterWeb.ConnCase, async: false

  setup do
    prev = Application.get_env(:cors_plug, :origin)
    on_exit(fn -> Application.put_env(:cors_plug, :origin, prev) end)
    :ok
  end

  defp acao(conn, origin) do
    conn
    |> put_req_header("origin", origin)
    |> get("/api/v1/health")
    |> get_resp_header("access-control-allow-origin")
  end

  test "a runtime allow-list is honoured: listed origin echoed, others get no header", %{
    conn: conn
  } do
    Application.put_env(:cors_plug, :origin, ["https://ops-center.example.org"])

    assert acao(conn, "https://ops-center.example.org") == ["https://ops-center.example.org"]
    assert acao(build_conn(), "https://evil.example") == []
  end

  test "the permissive default still answers *", %{conn: conn} do
    Application.put_env(:cors_plug, :origin, ["*"])
    assert acao(conn, "https://anything.example") == ["*"]
  end
end
