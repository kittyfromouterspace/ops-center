defmodule OpsCenterWeb.Plugs.RateLimitTest do
  # async: false — flips the global :disable_rate_limit opt-out.
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias OpsCenterWeb.Plugs.RateLimit

  setup do
    previous = Application.get_env(:ops_center, :disable_rate_limit)
    Application.put_env(:ops_center, :disable_rate_limit, false)
    on_exit(fn -> Application.put_env(:ops_center, :disable_rate_limit, previous) end)

    # A unique IP per test keeps the shared ETS counters from leaking across tests.
    ip = {203, 0, 113, :rand.uniform(250)}
    {:ok, ip: ip}
  end

  defp hit(ip, opts) do
    :get
    |> conn("/")
    |> Map.put(:remote_ip, ip)
    |> RateLimit.call(RateLimit.init(opts))
  end

  test "denies past the limit within one bucket", %{ip: ip} do
    opts = [bucket: :"t_auth_#{System.unique_integer([:positive])}", limit: 3, window_ms: 60_000]

    for _ <- 1..3, do: refute(hit(ip, opts).halted)

    denied = hit(ip, opts)
    assert denied.halted
    assert denied.status == 429
  end

  # The regression: phone API polling from the operator's NAT IP filled the
  # counter the 10/min sign-in pipeline reads, so browser login got 429.
  test "traffic in one bucket does not consume another bucket's budget", %{ip: ip} do
    n = System.unique_integer([:positive])
    api = [bucket: :"t_api_#{n}", limit: 100, window_ms: 60_000]
    auth = [bucket: :"t_auth_#{n}", limit: 3, window_ms: 60_000]

    for _ <- 1..50, do: refute(hit(ip, api).halted)

    refute hit(ip, auth).halted
  end

  # B-3022: watch pair/poll retries must not consume the phone app's budget.
  test "saturating the watch bucket does not deny api or auth from the same IP", %{ip: ip} do
    n = System.unique_integer([:positive])
    watch = [bucket: :"t_watch_#{n}", limit: 100, window_ms: 60_000, json: true]
    api = [bucket: :"t_api_#{n}", limit: 10, window_ms: 60_000, json: true]
    auth = [bucket: :"t_auth_#{n}", limit: 3, window_ms: 60_000]

    for _ <- 1..100, do: refute(hit(ip, watch).halted)

    refute hit(ip, api).halted
    refute hit(ip, auth).halted
  end

  test "a denied API response has Retry-After and a JSON body", %{ip: ip} do
    opts = [
      bucket: :"t_json_#{System.unique_integer([:positive])}",
      limit: 1,
      window_ms: 60_000,
      json: true
    ]

    refute hit(ip, opts).halted

    denied = hit(ip, opts)
    assert denied.status == 429
    assert denied.halted

    [retry_after] = get_resp_header(denied, "retry-after")
    assert String.to_integer(retry_after) > 0
    [content_type] = get_resp_header(denied, "content-type")
    assert content_type =~ "application/json"

    assert Jason.decode!(denied.resp_body) == %{
             "error" => "rate_limited",
             "retry_after" => String.to_integer(retry_after)
           }
  end

  test "the browser auth pipeline still gets an HTML body and Retry-After", %{ip: ip} do
    opts = [bucket: :"t_html_#{System.unique_integer([:positive])}", limit: 1, window_ms: 60_000]
    refute hit(ip, opts).halted

    denied = hit(ip, opts)
    assert denied.status == 429
    assert [header] = get_resp_header(denied, "retry-after")
    assert String.to_integer(header) > 0
    [content_type] = get_resp_header(denied, "content-type")
    assert content_type =~ "text/html"
    assert denied.resp_body =~ "Too many requests"
  end

  test "a bucket is required" do
    assert_raise KeyError, fn -> hit({203, 0, 113, 1}, limit: 1) end
  end

  test "the test-harness opt-out skips counting" do
    Application.put_env(:ops_center, :disable_rate_limit, true)
    conn = hit({203, 0, 113, 2}, bucket: :t_off, limit: 0)
    refute conn.halted
    assert get_resp_header(conn, "retry-after") == []
  end
end
