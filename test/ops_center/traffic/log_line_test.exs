defmodule OpsCenter.Traffic.LogLineTest do
  @moduledoc """
  B-3235: the HAProxy httplog parser. Fixture lines are real shapes: the
  pre-capture lines are copied from prod (server5, 2026-11-29), the capture
  block is what haproxy 2.8 emitted for these headers in a local container.
  """

  use ExUnit.Case, async: true

  alias OpsCenter.Traffic.LogLine

  @old_line ~s|104.22.167.12:11526 [29/Nov/2026:10:59:16.275] ft_https~ be_third_app/s4 0/0/35/37/73 200 8852 - - --NI 31/31/0/0/0 0/0 "GET /?__originprobe=1795949956153253996 HTTP/1.1"|

  @new_line "162.158.239.123:13064 [29/Nov/2026:10:59:16.408] ft_https~ be_example_app/s4 0/0/36/124/160 200 13154 - - --NI 32/32/1/0/0 0/0 " <>
              "{app.example.com|203.0.113.7|de|https://www.google.com/search?q=a#7Cb|Mozilla/5.0 #22quoted#22 #7Bbrace#7D #7C pipe #23hash} " <>
              ~s|"GET /search/123?q=x HTTP/1.1"|

  describe "pre-capture lines (the 30 days already in VictoriaLogs)" do
    test "parse with every capture nil and no countable client" do
      assert {:ok, l} = LogLine.parse(@old_line)

      assert l.peer_ip == "104.22.167.12"
      assert l.frontend == "ft_https~"
      assert l.backend == "be_third_app"
      assert l.slot == "s4"
      assert l.tr_ms == 37
      assert l.ta_ms == 73
      assert l.status == 200
      assert l.bytes == 8852
      assert l.method == "GET"
      assert l.path == "/"
      assert l.query == "__originprobe=1795949956153253996"

      refute l.captured?
      assert l.host == nil and l.user_agent == nil and l.country == nil

      # The peer is a Cloudflare edge here: it must never be counted as a visitor.
      assert l.client_ip == nil
    end
  end

  describe "lines with the B-3235 capture block" do
    test "split into the five declared headers, unescaped" do
      assert {:ok, l} = LogLine.parse(@new_line)

      assert l.captured?
      assert l.host == "app.example.com"
      assert l.cf_client_ip == "203.0.113.7"
      assert l.country == "DE"
      assert l.referer == "https://www.google.com/search?q=a|b"
      assert l.user_agent == ~s|Mozilla/5.0 "quoted" {brace} \| pipe #hash|
      assert l.path == "/search/123"
      assert l.query == "q=x"
    end

    test "the client is CF-Connecting-IP when Cloudflare set it" do
      assert {:ok, %{client_ip: "203.0.113.7"}} = LogLine.parse(@new_line)
    end

    test "an empty CF-Connecting-IP means a direct client: the peer is the client" do
      line = String.replace(@new_line, "|203.0.113.7|", "||")
      assert {:ok, %{cf_client_ip: nil, client_ip: "162.158.239.123"}} = LogLine.parse(line)
    end

    test "empty captures are nil, not empty strings" do
      line =
        ~s|127.0.0.1:56022 [29/Nov/2026:11:21:54.801] ft_https be_demo/<NOSRV> 41/-1/-1/-1/41 200 73 - - LR-- 1/1/0/0/0 0/0 {x\|\|\|\|} "GET /health HTTP/1.1"|

      assert {:ok, l} = LogLine.parse(line)
      assert l.captured?
      assert l.host == "x"

      assert l.cf_client_ip == nil and l.country == nil and l.referer == nil and
               l.user_agent == nil

      assert l.slot == "<NOSRV>"
      assert l.tr_ms == -1
    end

    test "a block that is not the five-field shape is treated as uncaptured, never misassigned" do
      line = String.replace(@new_line, "|de|", "|")
      assert {:ok, %{captured?: false, host: nil, client_ip: nil}} = LogLine.parse(line)
    end
  end

  test "anything that is not an httplog request line is :error" do
    assert LogLine.parse("Server be_example_app/s4 is DOWN, reason: Layer4 timeout") == :error
    assert LogLine.parse("") == :error
    assert LogLine.parse(nil) == :error
  end

  test "a bad request without a quoted request still parses its counters" do
    line =
      "1.2.3.4:5 [29/Nov/2026:11:00:00.000] ft_https~ ft_https/<NOSRV> -1/-1/-1/-1/0 400 0 - - CR-- 1/1/0/0/0 0/0 \"<BADREQ>\""

    assert {:ok, l} = LogLine.parse(line)
    assert l.status == 400
    assert l.method == "<BADREQ>"
    assert l.path == nil
  end

  test "decode/1 reverses haproxy's #XX escaping" do
    assert LogLine.decode("a#7Cb#22c#23d") == ~s(a|b"c#d)
    assert LogLine.decode("plain") == "plain"
  end
end
