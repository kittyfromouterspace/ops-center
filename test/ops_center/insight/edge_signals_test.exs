defmodule OpsCenter.Insight.EdgeSignalsTest do
  @moduledoc """
  B-2746: edge signals — the HAProxy log parser, the scan-pattern emitter,
  and the cross-source correlation fixture.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.EdgeSignals
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Scorer
  alias OpsCenter.Insight.Signal

  require Ash.Query

  setup do
    :persistent_term.put({__MODULE__, :lines}, [])
    Application.put_env(:ops_center, :victoria_logs_client, __MODULE__.StubClient)

    on_exit(fn ->
      Application.delete_env(:ops_center, :victoria_logs_client)
      Application.delete_env(:ops_center, :cloudflare_ranges)
      :persistent_term.erase({__MODULE__, :lines})
    end)

    :ok
  end

  defp feed(lines) do
    :persistent_term.put(
      {__MODULE__, :lines},
      :persistent_term.get({__MODULE__, :lines}, []) ++ List.wrap(lines)
    )
  end

  # A `cf` of nil is a pre-B-3235 line (no capture block); a binary is the
  # sanitised CF-Connecting-IP written as the second captured field.
  defp haproxy_line(ip, backend, status, path, cf \\ nil) do
    captures =
      if is_binary(cf),
        do: " {blog.test|#{cf}|DE|-|Mozilla/5.0}",
        else: ""

    then(
      "#{ip}:53237 [14/Nov/2026:13:52:24.525] ft_https~ #{backend}/s4 0/0/0/604/604 #{status} 790 - - --VN 37/37/1/0/0 0/0#{captures} \"GET #{path} HTTP/1.1\"",
      fn line -> %{"_time" => "t-#{:erlang.unique_integer()}", "_msg" => line} end
    )
  end

  defp unrouted_line(ip, status, path) do
    %{
      "_time" => "t-#{:erlang.unique_integer()}",
      "_msg" =>
        "#{ip}:53237 [14/Nov/2026:13:52:24.525] ft_https~ ft_https/<NOSRV> -1/-1/-1/-1/0 #{status} 217 - - SC-- 32/28/0/0/0 0/0 \"GET #{path} HTTP/1.1\""
    }
  end

  describe "parse_line/1" do
    test "extracts ip, backend, status, method, path" do
      [parsed] =
        EdgeSignals.parse_line(%{
          "_msg" =>
            "198.51.100.99:53237 [14/Nov/2026:13:52:24.525] ft_https~ be_ops_center/s4 0/0/0/604/604 200 790 - - --VN 37/37/1/0/0 0/0 \"GET /live/longpoll HTTP/1.1\""
        })

      assert parsed == %{
               ip: "198.51.100.99",
               peer_ip: "198.51.100.99",
               via_cloudflare: false,
               unknown_client: false,
               backend: "be_ops_center",
               routed: true,
               status: 200,
               method: "GET",
               path: "/live/longpoll"
             }
    end

    test "B-3225: a CF line keys on CF-Connecting-IP, not the TCP peer" do
      [parsed] =
        EdgeSignals.parse_line(%{
          "_msg" =>
            "104.23.235.33:53237 [14/Nov/2026:13:52:24.525] ft_https~ be_blog/s4 0/0/0/604/604 404 790 - - --VN 37/37/1/0/0 0/0 {blog.test|203.0.113.9|DE|-|Mozilla/5.0} \"GET /wp-admin.php HTTP/1.1\""
        })

      assert parsed.ip == "203.0.113.9"
      assert parsed.peer_ip == "104.23.235.33"
      assert parsed.via_cloudflare
      refute parsed.unknown_client
    end

    test "B-3225: a pre-capture line from a CF peer is labelled unknown" do
      # A line with NO capture block cannot attribute the client. A CF peer
      # here must not be reported as the source_ip of a scan.
      Application.put_env(:ops_center, :cloudflare_ranges, ["104.16.0.0/12"])

      [parsed] =
        EdgeSignals.parse_line(%{
          "_msg" =>
            "104.23.235.33:53237 [14/Nov/2026:13:52:24.525] ft_https~ be_blog/s4 0/0/0/604/604 404 790 - - --VN 37/37/1/0/0 0/0 \"GET /wp-admin.php HTTP/1.1\""
        })

      assert parsed.unknown_client
      assert parsed.ip == "104.23.235.33"
    end

    # B-3235: the haproxy role now appends five request captures as a `{…}`
    # block before the request. The shape below is what haproxy 2.8 emitted
    # for these headers on 2026-11-29 (including its `#XX` escaping of `|`,
    # `"`, `{`, `}`, `#`); the edge parser must read it unchanged.
    test "a line carrying the B-3235 capture block parses exactly as before" do
      [parsed] =
        EdgeSignals.parse_line(%{
          "_msg" =>
            "162.158.239.123:13064 [29/Nov/2026:10:59:16.408] ft_https~ be_example_app/s4 0/0/36/124/160 404 13154 - - --NI 32/32/1/0/0 0/0 " <>
              "{app.example.com|203.0.113.7|DE|https://www.google.com/search?q=a#7Cb|Mozilla/5.0 #22quoted#22 #7Bbrace#7D #7C pipe #23hash} " <>
              "\"GET /wp-login.php HTTP/1.1\""
        })

      # B-3225: the captured CF-Connecting-IP is the client, not the edge.
      assert parsed == %{
               ip: "203.0.113.7",
               peer_ip: "162.158.239.123",
               via_cloudflare: true,
               unknown_client: false,
               backend: "be_example_app",
               routed: true,
               status: 404,
               method: "GET",
               path: "/wp-login.php"
             }
    end

    test "a TCP health line without a request parses to nothing" do
      assert EdgeSignals.parse_line(%{
               "_msg" => "10.0.0.1:80 [date] ft~ be_x/s1 0/0/0/0/0 200 --"
             }) == []
    end
  end

  describe "scan/1" do
    test "one IP 404-scanning two domains emits ONE edge_scan with the IP as a root entity" do
      for i <- 0..9,
          backend <- ["be_blog", "be_example_app"] do
        feed([haproxy_line("203.0.113.9", backend, 404, "/wp-admin.php?#{i}")])
      end

      assert emitted = EdgeSignals.scan(DateTime.utc_now())
      assert emitted == 1

      assert {:ok, [sig]} =
               Signal
               |> Ash.Query.filter(
                 kind == :security and
                   fragment("?::text LIKE ?", source_ref, ^"security:edge_scan:%")
               )
               |> Ash.read(authorize?: false)

      assert "source_ip:203.0.113.9" in sig.entities
      assert "project:blog" in sig.entities
      assert "project:example_app" in sig.entities

      # B-3226: a pure 404/403 spray is probe evidence — nothing landed.
      assert sig.facts["exploitation_evidence"] == 0.0
      assert sig.facts["sensitive_hits"] == 0

      # Second scan inside the cooldown: held.
      assert 0 = EdgeSignals.scan(DateTime.utc_now())
    end

    test "B-3225: a CF-proxied scan is attributed to the header client, not the edge" do
      for i <- 0..9,
          backend <- ["be_blog", "be_example_app"] do
        feed([
          haproxy_line("104.23.235.33", backend, 404, "/wp-admin.php?#{i}", "203.0.113.9")
        ])
      end

      assert 1 = EdgeSignals.scan(DateTime.utc_now())

      assert {:ok, [sig]} =
               Signal
               |> Ash.Query.filter(
                 kind == :security and
                   fragment("?::text LIKE ?", source_ref, ^"security:edge_scan:%")
               )
               |> Ash.read(authorize?: false)

      assert "source_ip:203.0.113.9" in sig.entities
      refute "source_ip:104.23.235.33" in sig.entities
      assert sig.facts["via_cloudflare"] == true
      assert sig.facts["source_ip"] == "203.0.113.9"
    end

    test "B-3225: a CF peer without a header never becomes a source_ip entity" do
      Application.put_env(:ops_center, :cloudflare_ranges, ["104.16.0.0/12"])

      for _ <- 1..41 do
        feed([haproxy_line("104.23.235.33", "be_blog", 404, "/wp-admin.php")])
      end

      assert 1 = EdgeSignals.scan(DateTime.utc_now())

      assert {:ok, [sig]} =
               Signal
               |> Ash.Query.filter(
                 kind == :security and
                   fragment("?::text LIKE ?", source_ref, ^"security:edge_unknown:%")
               )
               |> Ash.read(authorize?: false)

      assert "edge:via_cloudflare_unknown_client" in sig.entities
      refute "source_ip:104.23.235.33" in sig.entities
      assert sig.facts["source_label"] == "via_cloudflare_unknown_client"
    end

    test "normal browsing (few 4xx on one backend) emits nothing" do
      feed([haproxy_line("198.51.100.99", "be_blog", 404, "/missing")])
      assert 0 = EdgeSignals.scan(DateTime.utc_now())
    end

    test "a 5xx burst on one backend emits edge_5xx_burst" do
      feed(for _ <- 1..21, do: haproxy_line("203.0.113.9", "be_blog", 503, "/"))

      assert 1 = EdgeSignals.scan(DateTime.utc_now())

      assert {:ok, [sig]} =
               Signal
               |> Ash.Query.filter(
                 kind == :security and
                   fragment("?::text LIKE ?", source_ref, ^"security:edge5xx:%")
               )
               |> Ash.read(authorize?: false)

      assert sig.facts["backend"] == "be_blog"
      assert sig.facts["window_count"] == 21
    end

    test "503s HAProxy answers itself for an unserved Host are not a 5xx burst" do
      # `ft_https~ ft_https/<NOSRV>`: no backend matched (bare IP, unconfigured
      # www., a stray domain). Seen in prod 2026-11-30 as "81 5xx on ft_https".
      feed(for _ <- 1..30, do: unrouted_line("203.0.113.9", 503, "/"))

      assert 0 = EdgeSignals.scan(DateTime.utc_now())
    end

    test "a backend with every server down is still a 5xx burst" do
      feed(
        for _ <- 1..21,
            do: %{
              "_time" => "t-#{:erlang.unique_integer()}",
              "_msg" =>
                "203.0.113.9:53237 [14/Nov/2026:13:52:24.525] ft_https~ be_blog/<NOSRV> -1/-1/-1/-1/0 503 217 - - SC-- 1/1/0/0/0 0/0 \"GET / HTTP/1.1\""
            }
      )

      assert 1 = EdgeSignals.scan(DateTime.utc_now())
    end

    test "an unrouted 503 on a sensitive path is not exploitation evidence" do
      feed(
        for(i <- 1..41, do: haproxy_line("198.51.100.7", "be_blog", 404, "/missing-#{i}")) ++
          [unrouted_line("198.51.100.7", 503, "/.env")]
      )

      assert 1 = EdgeSignals.scan(DateTime.utc_now())

      assert {:ok, [sig]} =
               Signal
               |> Ash.Query.filter(
                 kind == :security and
                   fragment("?::text LIKE ?", source_ref, ^"security:edge_scan:%")
               )
               |> Ash.read(authorize?: false)

      assert sig.facts["sensitive_hits"] == 0
      assert sig.facts["exploitation_evidence"] == 0.0
    end

    test "B-2835: an internal RFC1918 4xx burst raises edge_internal_traffic, NOT edge_scan" do
      # The example_app-ingest shape: ~41 404s on one backend in the window.
      for _ <- 1..41,
          do:
            feed([
              haproxy_line(
                "172.20.4.189",
                "be_meilisearch",
                404,
                "/indexes/trademarks_ipaustralia/search"
              )
            ])

      assert 1 = EdgeSignals.scan(DateTime.utc_now())

      assert {:ok, [sig]} =
               Signal
               |> Ash.Query.filter(
                 kind == :security and
                   fragment(
                     "?::text LIKE ?",
                     source_ref,
                     ^"security:edge_internal:172.20.4.189%"
                   )
               )
               |> Ash.read(authorize?: false)

      assert sig.facts["rule"] == "edge_internal_traffic"
      assert sig.facts["severity"] == "info"
      assert sig.facts["standalone"] == false
      assert "edge:internal" in sig.entities
      assert sig.facts["window_count"] == 41

      # And nothing leaked into the edge_scan class.
      assert {:ok, []} =
               Signal
               |> Ash.Query.filter(
                 kind == :security and
                   fragment("?::text LIKE ?", source_ref, ^"security:edge_scan:%")
               )
               |> Ash.read(authorize?: false)

      # Held on the next pass (same 1h cooldown).
      assert 0 = EdgeSignals.scan(DateTime.utc_now())
    end

    test "B-2835: low-volume internal traffic emits nothing" do
      feed([haproxy_line("172.20.4.165", "be_ops_center", 404, "/api/missing")])
      assert 0 = EdgeSignals.scan(DateTime.utc_now())
    end

    test "B-3226: a 2xx on a sensitive path grades the scan as exploitation evidence" do
      # Same spray as the first test, plus ONE successful /admin fetch — the
      # probing LANDED, so the whole window grades 1.0, sensitive_hits >= 1.
      for i <- 0..9,
          backend <- ["be_blog", "be_example_app"] do
        feed([haproxy_line("203.0.113.31", backend, 404, "/wp-admin.php?#{i}")])
      end

      feed([haproxy_line("203.0.113.31", "be_blog", 200, "/admin")])

      assert 1 = EdgeSignals.scan(DateTime.utc_now())

      assert {:ok, [sig]} =
               Signal
               |> Ash.Query.filter(
                 kind == :security and
                   fragment("?::text LIKE ?", source_ref, ^"security:edge_scan:203.0.113.31%")
               )
               |> Ash.read(authorize?: false)

      assert sig.facts["exploitation_evidence"] == 1.0
      assert sig.facts["sensitive_hits"] == 1
    end
  end

  describe "cross-source correlation (SourceCross)" do
    test "the same IP on the edge AND brute-forcing sshd is ONE situation rooted at the IP" do
      edge = %{
        kind: :security,
        source_ref: "security:edge_scan:203.0.113.9:1",
        entities: ["source_ip:203.0.113.9", "edge:scan", "project:blog"],
        facts: %{
          "source" => "edge",
          "rule" => "edge_scan",
          "severity" => "warning",
          "message" => "20 4xx from 203.0.113.9",
          "source_ip" => "203.0.113.9",
          "standalone" => true
        },
        observed_at: ~U[2026-11-14 13:00:00Z],
        metadata: %{}
      }

      sshd = %{
        kind: :security,
        source_ref: "security:sshd:server5:203.0.113.9:2",
        entities: ["server:server5", "sshd:ssh_auth_failure_burst", "source_ip:203.0.113.9"],
        facts: %{
          "source" => "sshd",
          "rule" => "ssh_auth_failure_burst",
          "severity" => "warning",
          "message" => "12 auth failures from 203.0.113.9",
          "source_ip" => "203.0.113.9"
        },
        observed_at: ~U[2026-11-14 13:10:00Z],
        metadata: %{}
      }

      observations = Enum.map([edge, sshd], &Correlator.security_observation/1)

      situations =
        observations
        |> Correlator.correlate(EntityGraph.empty(), [])
        |> Enum.map(fn s ->
          s = Map.put(s, :ownership, "unowned")
          by_ref = Map.new(observations, fn o -> {o.ref, o} end)

          Map.merge(
            s,
            Scorer.score(
              s,
              Enum.map(s.members, &Map.fetch!(by_ref, &1)),
              ~U[2026-11-14 13:10:00Z]
            )
          )
        end)

      assert [sit] = Enum.filter(situations, &(&1.rule == "source_cross"))
      assert sit.key == "source_cross:source_ip:203.0.113.9"
      assert sit.root_entities == ["source_ip:203.0.113.9"]
      assert length(sit.members) == 2
    end
  end
end

defmodule OpsCenter.Insight.EdgeSignalsTest.StubClient do
  @moduledoc false
  def query_cluster(_q, _opts) do
    {:ok, :persistent_term.get({OpsCenter.Insight.EdgeSignalsTest, :lines}, []), []}
  end
end
