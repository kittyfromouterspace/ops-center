defmodule OpsCenterWeb.Plugs.InternalOnly do
  @moduledoc """
  Halts with a 404 when a request for one of the guarded `:paths` does not
  originate from the internal network. Any other path passes straight through.

  Sits in front of observability endpoints (`/metrics`) that must stay
  reachable for mesh scrapers (VictoriaMetrics, host-local daemons) but
  invisible to the public internet.

  ## The path scope is load-bearing

  This runs in the endpoint pipeline, so it sees EVERY request, not just the
  ones destined for the plug it guards. An unscoped version of this plug 404s
  the entire site for every non-RFC1918 client — which is exactly what it did
  on 2026-08-30: the public UI, `/mcp`, the OAuth callbacks and the GitHub
  deploy webhook all went dark for ~35 minutes, and servers 6/7 (the only
  hosts with no local ops_center VM to post to directly) lost heartbeats and
  telemetry, blinding the reconciler into a `swap_start_new` loop.

  So `call/2` checks `request_path` FIRST and only then judges the source.
  Guarded paths are matched exactly; `/metrics` does not guard `/metrics/foo`.

  Runs AFTER the `RemoteIp` endpoint plug, so `conn.remote_ip` already
  reflects X-Forwarded-For on edge-proxied requests: HAProxy runs
  `option forwardfor`, appending the real client IP rightmost, so a spoofed
  header from the internet can never win. Direct mesh traffic (fc-bridge,
  WireGuard, cluster bridge) carries no forwarding header, so the raw socket
  source is used — all of those networks are RFC1918.
  """

  import Bitwise
  import Plug.Conn

  # {base, prefix} CIDRs covering the internal IPv4 space.
  @v4_private [
    {{127, 0, 0, 0}, 8},
    {{10, 0, 0, 0}, 8},
    {{172, 16, 0, 0}, 12},
    {{192, 168, 0, 0}, 16},
    {{169, 254, 0, 0}, 16}
  ]

  @default_paths ["/metrics"]

  @doc """
  Accepts `paths: ["/metrics", ...]` — the exact request paths to guard.
  Defaults to `#{inspect(@default_paths)}`.
  """
  def init(opts), do: Keyword.get(opts, :paths, @default_paths)

  def call(%Plug.Conn{request_path: path} = conn, paths) do
    if path in paths and not internal?(conn.remote_ip) do
      conn
      |> send_resp(:not_found, "Not Found")
      |> halt()
    else
      conn
    end
  end

  defp internal?({a, b, c, d} = ip) when is_integer(a) and is_integer(b) and is_integer(c) and is_integer(d) do
    Enum.any?(@v4_private, fn {base, prefix} -> in_v4_cidr?(ip, base, prefix) end)
  end

  # IPv4-mapped IPv6 (::ffff:a.b.c.d) — judge it as plain v4.
  defp internal?({0, 0, 0, 0, 0, 0xFFFF, upper, lower}) do
    internal?({div(upper, 0x100), rem(upper, 0x100), div(lower, 0x100), rem(lower, 0x100)})
  end

  defp internal?(v6) when is_tuple(v6) and tuple_size(v6) == 8 do
    loopback_v6?(v6) or unique_local_v6?(v6) or link_local_v6?(v6)
  end

  defp internal?(_), do: false

  defp in_v4_cidr?({a, b, c, d}, {x, y, z, w}, prefix) do
    # Parens are load-bearing: &&& binds LOOSER than ==, so
    # `addr &&& mask == base &&& mask` parses as `addr &&& false`.
    mask = -1 <<< (32 - prefix)

    ((a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d) &&& mask) ==
      ((x <<< 24 ||| y <<< 16 ||| z <<< 8 ||| w) &&& mask)
  end

  defp loopback_v6?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback_v6?(_), do: false

  # fc00::/7 — unique local addresses (top 7 bits 1111_110X).
  defp unique_local_v6?({first, _, _, _, _, _, _, _}), do: (first &&& 0xFE00) == 0xFC00

  # fe80::/10 — link local.
  defp link_local_v6?({first, _, _, _, _, _, _, _}) do
    first >= 0xFE80 and first <= 0xFEBF
  end
end
