defmodule OpsCenterWeb.SocketLogRedactionTest do
  @moduledoc """
  B-4848: the API socket takes its credential as the `token` connect param.
  Neither an accepted nor a refused token may reach the logs (prod :info logs
  are shipped to the log store, where log tools can read them).
  """
  use OpsCenterWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenterWeb.ApiSocket

  @secret "sekrit-token-value-#{System.unique_integer([:positive])}"

  setup do
    prev = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: prev) end)
  end

  test "a logged socket connect does not carry the token value" do
    # The exact event Phoenix.Socket emits at the end of a connect; driving it
    # directly exercises Phoenix.Logger's real formatting + filtering.
    log =
      capture_log([level: :debug], fn ->
        :telemetry.execute([:phoenix, :socket_connected], %{duration: 1_000}, %{
          endpoint: OpsCenterWeb.Endpoint,
          transport: :websocket,
          params: %{"token" => @secret, "vsn" => "2.0.0"},
          connect_info: %{},
          vsn: "2.0.0",
          user_socket: ApiSocket,
          result: :error,
          serializer: Phoenix.Socket.V2.JSONSerializer,
          log: :info
        })
      end)

    assert log =~ "ApiSocket"
    refute log =~ @secret
  end

  test "the parameter filter covers credential names" do
    filtered =
      Phoenix.Logger.filter_values(%{
        "token" => "a",
        "api_key" => "b",
        "secret" => "c",
        "code" => "d",
        "cookie" => "e",
        "password" => "f"
      })

    assert Enum.all?(Map.values(filtered), &(&1 == "[FILTERED]"))
  end
end
