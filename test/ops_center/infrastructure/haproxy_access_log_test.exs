defmodule OpsCenter.Infrastructure.HaproxyAccessLogTest do
  @moduledoc """
  B-33: the public edge's access log goes to VictoriaLogs, readable by anyone
  with log access. `option httplog` ends each line with the raw request line,
  query string included, so a credential in a URL (a Jira webhook's `?token=`,
  a reset link) was stored verbatim. The Referer capture leaked the same one
  hop later.

  The edge now logs HAProxy's httplog format with only the request field
  changed (method, path without query, version), so every parser of the line
  keeps working.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Traffic.Classifier
  alias OpsCenter.Traffic.LogLine

  @template Path.expand(
              "../../../infrastructure/roles/haproxy/templates/haproxy-base.cfg.j2",
              __DIR__
            )

  # HAProxy's built-in `option httplog` format (identical in 2.8 and 3.x).
  @httplog "%ci:%cp [%tr] %ft %b/%s %TR/%Tw/%Tc/%Tr/%Ta %ST %B %CC %CS %tsc %ac/%fc/%bc/%sc/%rc %sq/%bq %hr %hs %{+Q}r"
  @expected ~s(log-format "#{String.replace(@httplog, "%{+Q}r", ~S(\"%HM %HP %HV\"))}")

  setup_all do
    template = File.read!(@template)

    %{
      template: template,
      https: frontend(template, "ft_https"),
      http: frontend(template, "ft_http")
    }
  end

  describe "the public frontends log paths, never query strings" do
    test "ft_https and ft_http log httplog with only the request field changed", ctx do
      for {name, block} <- [ft_https: ctx.https, ft_http: ctx.http] do
        assert [line] = Regex.run(~r/^\s*log-format .*$/m, block), "#{name} has no log-format"
        assert String.trim(line) == @expected, "#{name}: #{line}"
      end
    end

    test "nothing in either frontend logs the raw request line or the query", ctx do
      for block <- [ctx.https, ctx.http],
          [line] <- Regex.scan(~r/^\s*log-format .*$/m, block) do
        refute line =~ ~r/%\{[^}]*\}r|%r\b|%HU|%HQ|\bquery\b|capture\.req\.uri/
      end
    end

    test "defaults keep option httplog for the tcp-mode fragments", ctx do
      [_, defaults] = String.split(ctx.template, "\ndefaults\n", parts: 2)
      defaults = defaults |> String.split(~r/\n(frontend|backend) /, parts: 2) |> hd()
      assert defaults =~ ~r/^\s*option\s+httplog\s*$/m
      refute defaults =~ "log-format"
    end

    test "the Referer capture is cut at the query string", %{https: https} do
      assert https =~ ~r/http-request capture req\.hdr\(Referer\),field\(1,\?\) len 192/
      refute https =~ ~r/http-request capture req\.hdr\(Referer\) len/
    end
  end

  # Written by haproxy 2.8 and 3.2 (podman, 2026-12-24) with the config above,
  # for a request to `/api/webhooks/ticketing/jira?token=…&a=b` with a Referer
  # of `https://app.example.org/reset?token=…&x=1`.
  @https_line ~S(127.0.0.1:51230 [24/Dec/2026:10:53:18.505] ft_https be_app/<NOSRV> 0/-1/-1/-1/0 200 73 - - LR-- 1/1/0/0/0 0/0 {app.example.org|||https://app.example.org/reset|Mozilla/5.0 test} "GET /api/webhooks/ticketing/jira HTTP/1.1")
  @http_line ~S(127.0.0.1:57136 [24/Dec/2026:10:53:18.558] ft_http ft_http/<NOSRV> 0/-1/-1/-1/0 301 116 - - LR-- 1/1/0/0/0 0/0 "GET /x HTTP/1.1")
  @badreq_line ~S(127.0.0.1:51252 [24/Dec/2026:10:53:18.584] ft_https ft_https/<NOSRV> -1/-1/-1/-1/0 400 0 - - PR-- 1/1/0/0/0 0/0 "<BADREQ> <BADREQ> <BADREQ>")

  describe "LogLine parses the new lines" do
    test "an ft_https line: path without query, captures intact" do
      assert {:ok, line} = LogLine.parse(@https_line)
      assert line.method == "GET"
      assert line.path == "/api/webhooks/ticketing/jira"
      assert line.query == nil
      assert line.status == 200
      assert line.bytes == 73
      assert line.captured?
      assert line.host == "app.example.org"
      assert line.referer == "https://app.example.org/reset"
      assert line.user_agent == "Mozilla/5.0 test"
    end

    test "a port-80 line without captures" do
      assert {:ok, line} = LogLine.parse(@http_line)
      assert {line.frontend, line.status, line.method, line.path} == {"ft_http", 301, "GET", "/x"}
      assert line.query == nil
      refute line.captured?
    end

    test "a bad request still parses and stays excluded" do
      assert {:ok, line} = LogLine.parse(@badreq_line)
      assert line.method == "<BADREQ>"
      assert Classifier.class(line) == :excluded
    end
  end

  defp frontend(template, name) do
    [_, rest] = String.split(template, "frontend #{name}\n", parts: 2)
    rest |> String.split(~r/\n(frontend|backend) /, parts: 2) |> hd()
  end
end
