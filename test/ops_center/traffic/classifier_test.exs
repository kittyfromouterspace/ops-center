defmodule OpsCenter.Traffic.ClassifierTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Traffic.Classifier

  defp line(attrs) do
    Map.merge(
      %{
        frontend: "ft_https~",
        backend: "be_example_app",
        slot: "s4",
        method: "GET",
        path: "/search",
        query: nil,
        captured?: true,
        user_agent: "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/131 Safari/537.36"
      },
      Map.new(attrs)
    )
  end

  describe "class/1" do
    test "a browser request is human" do
      assert Classifier.class(line(%{})) == :human
    end

    test "our own probes, health checks, internal API and ACME are excluded" do
      assert Classifier.class(line(path: "/", query: "__originprobe=123")) == :excluded
      assert Classifier.class(line(path: "/health")) == :excluded
      assert Classifier.class(line(path: "/api/internal/heartbeat")) == :excluded

      assert Classifier.class(line(path: "/.well-known/acme-challenge/x", backend: "be_certbot")) ==
               :excluded

      assert Classifier.class(line(method: "<BADREQ>", path: nil)) == :excluded
    end

    # 2026-11-29 prod: HAProxy's internal ft_meilisearch frontend (example_app's
    # own Meili queries) surfaced as a pseudo-project with a dead tile link.
    test "traffic on any frontend other than the public ft_https edge is excluded" do
      assert Classifier.class(
               line(
                 frontend: "ft_meilisearch",
                 backend: "be_meilisearch",
                 path: "/tasks",
                 captured?: false
               )
             ) ==
               :excluded

      assert Classifier.class(line(frontend: "ft_https~")) == :human
      assert Classifier.class(line(frontend: "ft_https")) == :human
    end

    test "a frontend-level answer (backend field = the frontend's own name) is excluded" do
      assert Classifier.class(line(backend: "ft_https", slot: "<NOSRV>")) == :excluded
    end

    test "a 503 from a backend with no healthy server is NOT excluded — users saw it" do
      assert Classifier.class(line(slot: "<NOSRV>")) == :human
    end

    test "LiveView transport is its own class" do
      assert Classifier.class(line(path: "/live/websocket")) == :live
      assert Classifier.class(line(path: "/live/longpoll")) == :live
    end

    test "crawlers, scripts, monitors and a missing User-Agent are bots" do
      for ua <- [
            "Googlebot/2.1",
            "curl/8.5.0",
            "python-requests/2.32",
            "GPTBot/1.2",
            "UptimeRobot/2.0"
          ] do
        assert Classifier.class(line(user_agent: ua)) == :bot, ua
      end

      assert Classifier.class(line(user_agent: nil)) == :bot
    end

    test "a pre-capture line cannot be judged on its User-Agent and counts as human" do
      assert Classifier.class(line(captured?: false, user_agent: nil)) == :human
    end
  end

  test "project_slug/1 reads be_<slug>" do
    assert Classifier.project_slug(%{backend: "be_other_app"}) == "other_app"
    assert Classifier.project_slug(%{backend: "ft_https"}) == "unattributed"
  end

  describe "route/1" do
    test "collapses ids, uuids, hashes and tokens" do
      assert Classifier.route("/users/123") == "/users/:id"

      assert Classifier.route("/marks/1b4e28ba-2fa1-11d2-883f-0016d3cca427/edit") ==
               "/marks/:uuid/edit"

      assert Classifier.route("/artifact/a066afd75629cafe") == "/artifact/:hash"
      assert Classifier.route("/reset/SFMyNTY.g2gDaAR3AnYxbQAAA") == "/reset/:token"
      assert Classifier.route("/about") == "/about"
    end

    test "static trees collapse to one route" do
      assert Classifier.route("/assets/js/app-59a061421df6.js") == "/assets/*"
      assert Classifier.route("/images/logo.png") == "/images/*"
      assert Classifier.route("/favicon.ico") == "/favicon.ico"
    end

    test "root, empty and deep paths" do
      assert Classifier.route("/") == "/"
      assert Classifier.route(nil) == "(none)"
      assert Classifier.route("/a/b/c/d/e/f/g/h") == "/a/b/c/d/e/f"
    end
  end

  describe "referrer_host/2" do
    test "the referring site's host, www stripped" do
      assert Classifier.referrer_host("https://www.google.com/search?q=x", []) == "google.com"
    end

    test "a self-referral (the project's own domains, incl. wildcards) is not a source" do
      assert Classifier.referrer_host("https://app.example.com/search", ["app.example.com"]) ==
               nil

      assert Classifier.referrer_host("https://api.app.example.com/x", ["app.example.com"]) == nil
      assert Classifier.referrer_host("https://a.llf.sh/", ["*.llf.sh"]) == nil
    end

    test "garbage and absence are nil" do
      assert Classifier.referrer_host(nil, []) == nil
      assert Classifier.referrer_host("not a url", []) == nil
    end
  end
end
