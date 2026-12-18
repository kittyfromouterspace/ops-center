defmodule OpsCenterWeb.Plugs.InternalOnlyTest do
  use OpsCenterWeb.ConnCase, async: true

  alias OpsCenterWeb.Plugs.InternalOnly

  @public "https://ops-center.example.org/metrics"

  describe "call/2" do
    test "allows RFC1918 sources (fc-bridge, WireGuard, cluster bridge, loopback)" do
      for ip <- [
            {192, 168, 104, 1},
            {192, 168, 105, 98},
            {10, 200, 4, 1},
            {10, 10, 1, 169},
            {172, 20, 0, 9},
            {127, 0, 0, 1}
          ] do
        conn =
          InternalOnly.call(%{build_conn(:get, @public) | remote_ip: ip}, InternalOnly.init([]))

        refute conn.halted, "expected #{inspect(ip)} to pass"
      end
    end

    test "allows IPv6 loopback, unique-local and link-local" do
      for ip <- [
            {0, 0, 0, 0, 0, 0, 0, 1},
            {0xFC00, 0, 0, 0, 0, 0, 0, 1},
            {0xFE80, 0, 0, 0, 0, 0, 0, 1}
          ] do
        conn =
          InternalOnly.call(%{build_conn(:get, @public) | remote_ip: ip}, InternalOnly.init([]))

        refute conn.halted, "expected #{inspect(ip)} to pass"
      end
    end

    test "allows IPv4-mapped IPv6 private sources" do
      # ::ffff:192.168.1.5
      conn =
        InternalOnly.call(
          %{build_conn(:get, @public) | remote_ip: {0, 0, 0, 0, 0, 0xFFFF, 0xC0A8, 0x0105}},
          InternalOnly.init([])
        )

      refute conn.halted
    end

    test "halts public IPv4 sources with a 404" do
      for ip <- [{8, 8, 8, 8}, {203, 0, 113, 7}, {1, 1, 1, 1}] do
        conn =
          InternalOnly.call(%{build_conn(:get, @public) | remote_ip: ip}, InternalOnly.init([]))

        assert conn.halted, "expected #{inspect(ip)} to be halted"
        assert conn.status == 404
      end
    end

    test "halts public IPv6 sources with a 404" do
      conn =
        InternalOnly.call(
          %{build_conn(:get, @public) | remote_ip: {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}},
          InternalOnly.init([])
        )

      assert conn.halted
      assert conn.status == 404
    end
  end

  describe "path scoping (2026-08-30 regression)" do
    # The plug runs in the ENDPOINT pipeline, so it sees every request. When it
    # judged the source IP without first checking the path, it 404'd the whole
    # site for the public internet: UI, /mcp, OAuth callbacks and the GitHub
    # deploy webhook. These pin the scope.
    @unguarded [
      "https://ops-center.example.org/",
      "https://ops-center.example.org/sign-in",
      "https://ops-center.example.org/mcp",
      "https://ops-center.example.org/api/webhooks/github",
      "https://ops-center.example.org/api/internal/heartbeat",
      "https://ops-center.example.org/metrics/extra"
    ]

    test "public sources pass through on every non-guarded path" do
      for url <- @unguarded do
        conn =
          InternalOnly.call(
            %{build_conn(:get, url) | remote_ip: {8, 8, 8, 8}},
            InternalOnly.init([])
          )

        refute conn.halted, "expected #{url} to pass for a public source"
        refute conn.status == 404
      end
    end

    test "guards only the configured paths" do
      opts = InternalOnly.init(paths: ["/private"])

      guarded =
        InternalOnly.call(
          %{build_conn(:get, "https://ops-center.example.org/private") | remote_ip: {8, 8, 8, 8}},
          opts
        )

      assert guarded.halted
      assert guarded.status == 404

      # /metrics is no longer guarded once :paths is overridden.
      open =
        InternalOnly.call(
          %{build_conn(:get, @public) | remote_ip: {8, 8, 8, 8}},
          opts
        )

      refute open.halted
    end

    test "internal sources still reach guarded paths" do
      conn =
        InternalOnly.call(
          %{build_conn(:get, @public) | remote_ip: {192, 168, 104, 1}},
          InternalOnly.init([])
        )

      refute conn.halted
    end

    test "defaults to guarding /metrics" do
      assert InternalOnly.init([]) == ["/metrics"]
    end
  end
end
