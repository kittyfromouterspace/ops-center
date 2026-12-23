defmodule OpsCenter.Monitoring.FinchConnectLoggerTest do
  @moduledoc """
  B-2839: the failed-connect logger names the endpoint and stays silent on
  success — so the next swap-window burst names its dialer, and the log
  stream gains nothing from healthy connects.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.Monitoring.FinchConnectLogger

  setup do
    prev = Application.get_env(:ops_center, FinchConnectLogger)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, FinchConnectLogger, prev),
        else: Application.delete_env(:ops_center, FinchConnectLogger)
    end)

    :ok
  end

  test "a failed connect logs scheme://host:port and the wrapped error" do
    meta = %{
      scheme: :http,
      host: "172.20.5.12",
      port: 4000,
      name: Req.Finch,
      error: Finch.Error.exception(:could_not_connect)
    }

    log =
      capture_log(fn ->
        FinchConnectLogger.handle_event([:finch, :connect, :stop], %{}, meta, :no_state)
      end)

    assert log =~ "connect FAILED http://172.20.5.12:4000"
    assert log =~ "could_not_connect"
  end

  test "a successful connect (no error key) logs nothing" do
    meta = %{scheme: :http, host: "172.20.5.1", port: 9428, name: Req.Finch}

    # capture_log sees every process's log lines, so an unrelated test's
    # warning can land here under load (B-29). Assert that THIS logger wrote
    # nothing, not that the whole node was silent.
    log =
      capture_log(fn ->
        FinchConnectLogger.handle_event([:finch, :connect, :stop], %{}, meta, :no_state)
      end)

    refute log =~ "FinchConnectLogger"
    refute log =~ "172.20.5.1:9428"
  end

  test "a request exception names the full request" do
    req = %Finch.Request{
      method: "POST",
      scheme: :http,
      host: "172.20.5.12",
      port: 4000,
      path: "/api/internal/build-queue/claim",
      query: nil,
      headers: [],
      body: nil
    }

    meta = %{
      request: req,
      kind: :error,
      reason: Finch.Error.exception(:connection_dead),
      stacktrace: []
    }

    log =
      capture_log(fn ->
        FinchConnectLogger.handle_event([:finch, :request, :exception], %{}, meta, :no_state)
      end)

    assert log =~
             "request EXCEPTION POST http://172.20.5.12:4000/api/internal/build-queue/claim"
  end

  test "a request-level error return names the full request (the B-2839 banner hook)" do
    req = %Finch.Request{
      method: "GET",
      scheme: :http,
      host: "172.20.5.12",
      port: 4000,
      path: "/api/internal/fleet/example_app",
      query: nil,
      headers: [],
      body: nil
    }

    meta = %{
      request: req,
      name: Req.Finch,
      result: {:error, Finch.Error.exception(:could_not_connect), []}
    }

    log =
      capture_log(fn ->
        FinchConnectLogger.handle_event([:finch, :request, :stop], %{}, meta, :no_state)
      end)

    assert log =~
             "request FAILED GET http://172.20.5.12:4000/api/internal/fleet/example_app"

    assert log =~ "could_not_connect"
  end

  test "a successful request result logs nothing" do
    req = %Finch.Request{
      method: "GET",
      scheme: :http,
      host: "x",
      port: 80,
      path: "/",
      query: nil,
      headers: [],
      body: nil
    }

    meta = %{request: req, name: Req.Finch, result: {:ok, {200, [], "ok"}}}

    assert capture_log(fn ->
             FinchConnectLogger.handle_event([:finch, :request, :stop], %{}, meta, :no_state)
           end) == ""
  end

  test "attach respects the config switch" do
    FinchConnectLogger.detach()
    Application.put_env(:ops_center, FinchConnectLogger, enabled: false)
    assert :ok = FinchConnectLogger.attach()
    # No handler registered under the B-2839 id.
    handlers = :telemetry.list_handlers([:finch])
    refute Enum.any?(handlers, &(&1.id == "b2839-finch-connect-failure-logger"))

    Application.delete_env(:ops_center, FinchConnectLogger)
    assert :ok = FinchConnectLogger.attach()
    handlers = :telemetry.list_handlers([:finch])
    assert Enum.any?(handlers, &(&1.id == "b2839-finch-connect-failure-logger"))
  after
    Application.delete_env(:ops_center, FinchConnectLogger)
    FinchConnectLogger.detach()
  end
end
