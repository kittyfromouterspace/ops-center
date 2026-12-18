defmodule OpsCenterWeb.Plugs.RateLimit do
  @moduledoc """
  Per-IP rate limiting plug.

  Every use names its own `:bucket`. The bucket is part of the counter key, so
  each pipeline counts only its own traffic. Before this, every pipeline shared
  one `auth:ip:<ip>` counter: an operator's phone polling the 60/min API
  (drift, mission-control, alerts, watch pairing) from the same NAT IP filled
  the counter that the 10/min sign-in pipeline checks, and the browser login
  got "Too many requests".

  B-3022 gave the watch its own `:watch` bucket (the watch pair/poll retries
  must not eat the phone's API budget) and made every denial carry
  `Retry-After` so clients can back off. JSON pipelines get a JSON error body;
  the browser sign-in pipeline keeps its HTML page.
  """
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, opts) do
    # Test harness opt-out: the suite issues far more than 60 /api/v1 calls
    # per minute from 127.0.0.1 (every test shares the one IP bucket), and
    # throttling tests measures the bucket, not the code.
    if Application.get_env(:ops_center, :disable_rate_limit, false) do
      conn
    else
      do_call(conn, opts)
    end
  end

  defp do_call(conn, opts) do
    bucket = Keyword.fetch!(opts, :bucket)
    limit = Keyword.get(opts, :limit, 10)
    window_ms = Keyword.get(opts, :window_ms, 60_000)
    # B-3022: API clients need a machine-readable 429 they can back off from.
    # Only the browser sign-in pipeline leaves this unset and keeps HTML.
    json? = Keyword.get(opts, :json, false)

    ip = conn.remote_ip |> :inet.ntoa() |> to_string()

    case hit(bucket, ip, limit, window_ms) do
      {:allow, _count} ->
        conn

      {:deny, retry_after_ms} ->
        deny(conn, retry_after_ms, json?)
    end
  end

  @doc """
  B-3023: the same per-IP decision for callers that have no `Plug.Conn`
  (the `/api/socket` upgrade request). Bucket naming stays in one place.
  """
  def allow?(bucket, ip, limit \\ 10, window_ms \\ 60_000) do
    if Application.get_env(:ops_center, :disable_rate_limit, false) do
      true
    else
      match?({:allow, _}, hit(bucket, ip, limit, window_ms))
    end
  end

  defp hit(bucket, ip, limit, window_ms) do
    OpsCenter.RateLimiter.hit("rl:#{bucket}:ip:#{ip}", window_ms, limit)
  end

  defp deny(conn, retry_after_ms, json?) do
    # Hammer reports milliseconds; Retry-After is delta-seconds. Never send 0,
    # or a client that obeys the header would spin.
    retry_after = max(1, div(retry_after_ms + 999, 1000))

    conn = put_resp_header(conn, "retry-after", Integer.to_string(retry_after))

    conn =
      if json? do
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          429,
          Jason.encode!(%{error: "rate_limited", retry_after: retry_after})
        )
      else
        conn
        |> put_resp_content_type("text/html")
        |> send_resp(429, "Too many requests. Please try again later.")
      end

    halt(conn)
  end
end
