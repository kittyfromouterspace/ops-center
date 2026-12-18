defmodule OpsCenter.Traffic.LogLine do
  @moduledoc """
  B-3235: parse one HAProxy `option httplog` line, as shipped to VictoriaLogs.

      162.158.239.123:13064 [29/Nov/2026:10:59:16.408] ft_https~ be_example_app/s4 \\
        0/0/36/124/160 200 13154 - - --NI 32/32/1/0/0 0/0 \\
        {app.example.com|203.0.113.7|DE|https://www.google.com/|Mozilla/5.0 …} "GET /search?q=x HTTP/1.1"

  The `{…}` block is the five request captures the haproxy role declares on
  `ft_https` (`haproxy-base.cfg.j2`), in this order: Host, CF-Connecting-IP,
  CF-IPCountry, Referer, User-Agent. HAProxy escapes `|`, `{`, `}`, `"` and
  `#` inside a capture as `#XX` (verified against haproxy 2.8), so the block
  always splits into exactly five fields; `decode/1` reverses the escaping.

  Lines from before the capture rollout have no block. They still parse, with
  `captured?: false` and every capture `nil` — those 30 days of history stay
  usable for request counts and latency, just not for visitors or sources.

  ## The client

  `client_ip` is the address to count as a visitor, or `nil` when it cannot be
  known:

    * captures present and CF-Connecting-IP set → that header. HAProxy deletes
      it unless the TCP peer is a Cloudflare edge (B-2176), so it is not a
      client's claim.
    * captures present, header empty → the TCP peer. Cloudflare always sends
      the header, so an empty one means the client connected directly.
    * no captures → `nil`. The peer may well be a Cloudflare edge, and
      counting edges as visitors is the B-3225 mistake.

  Pure; no I/O.
  """

  @line ~r/^(?<peer>\S+):\d+ \[[^\]]+\] (?<frontend>\S+) (?<backend>[^\/\s]+)\/(?<slot>\S+) -?\d+\/-?\d+\/-?\d+\/(?<tr>-?\d+)\/\+?(?<ta>-?\d+) (?<status>-?\d+) \+?(?<bytes>\d+) \S+ \S+ (?<term>\S+) \S+ \S+(?: \{(?<caps>[^}]*)\})?(?: \{[^}]*\})?(?: "(?<request>[^"]*)"?)?/

  @type t :: %{
          peer_ip: String.t(),
          frontend: String.t(),
          backend: String.t(),
          slot: String.t(),
          tr_ms: integer(),
          ta_ms: integer(),
          status: integer(),
          bytes: non_neg_integer(),
          termination: String.t(),
          captured?: boolean(),
          host: String.t() | nil,
          cf_client_ip: String.t() | nil,
          country: String.t() | nil,
          referer: String.t() | nil,
          user_agent: String.t() | nil,
          client_ip: String.t() | nil,
          method: String.t() | nil,
          path: String.t() | nil,
          query: String.t() | nil
        }

  @doc "Parse one `_msg`. `:error` for anything that is not an httplog request line."
  @spec parse(String.t() | nil) :: {:ok, t()} | :error
  def parse(msg) when is_binary(msg) do
    case Regex.named_captures(@line, msg) do
      nil -> :error
      m -> {:ok, build(m)}
    end
  end

  def parse(_), do: :error

  defp build(m) do
    caps = captures(m["caps"])
    {method, path, query} = request(m["request"])

    %{
      peer_ip: m["peer"],
      frontend: m["frontend"],
      backend: m["backend"],
      slot: m["slot"],
      tr_ms: String.to_integer(m["tr"]),
      ta_ms: String.to_integer(m["ta"]),
      status: String.to_integer(m["status"]),
      bytes: String.to_integer(m["bytes"]),
      termination: m["term"],
      captured?: caps != nil,
      host: caps && caps.host,
      cf_client_ip: caps && caps.cf_client_ip,
      country: caps && caps.country,
      referer: caps && caps.referer,
      user_agent: caps && caps.user_agent,
      client_ip: client_ip(caps, m["peer"]),
      method: method,
      path: path,
      query: query
    }
  end

  # An empty match group comes back as "" — no capture block on the line.
  defp captures(""), do: nil
  defp captures(nil), do: nil

  defp captures(block) do
    case String.split(block, "|") do
      [host, cf_ip, country, referer, ua] ->
        %{
          host: host |> block_value() |> downcase(),
          cf_client_ip: block_value(cf_ip),
          country: country |> block_value() |> upcase(),
          referer: block_value(referer),
          user_agent: block_value(ua)
        }

      # Not the five-field block this module documents (a hand-edited config,
      # a future sixth capture): treat as uncaptured rather than misassign.
      _ ->
        nil
    end
  end

  defp client_ip(nil, _peer), do: nil
  defp client_ip(%{cf_client_ip: ip}, _peer) when is_binary(ip), do: ip
  defp client_ip(_caps, peer), do: peer

  defp request(nil), do: {nil, nil, nil}
  defp request(""), do: {nil, nil, nil}

  defp request(req) do
    case String.split(req, " ", parts: 3) do
      [method, target | _] ->
        {path, query} =
          case String.split(target, "?", parts: 2) do
            [p, q] -> {p, q}
            [p] -> {p, nil}
          end

        {method, path, query}

      _ ->
        {req, nil, nil}
    end
  end

  defp block_value(""), do: nil
  defp block_value(v), do: decode(v)

  defp downcase(nil), do: nil
  defp downcase(v), do: String.downcase(v)

  defp upcase(nil), do: nil
  defp upcase(v), do: String.upcase(v)

  @doc """
  Reverse HAProxy's `#XX` capture escaping (`#7C` → `|`, `#22` → `"`).
  Invalid UTF-8 that results is replaced, never raised on.
  """
  @spec decode(String.t()) :: String.t()
  def decode(value) do
    ~r/#([0-9A-Fa-f]{2})/
    |> Regex.replace(value, fn _, hex -> <<String.to_integer(hex, 16)>> end)
    |> String.replace_invalid()
  end
end
