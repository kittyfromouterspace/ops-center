defmodule OpsCenter.Monitoring.ObjectStoreProbeTest do
  @moduledoc """
  B-2524: the per-bucket object-store probe. A bucket that returns 504 or
  times out yields an ObjectStoreDegraded finding after three samples; a
  healthy bucket yields none, and the finding says the healthy one is healthy.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.HealthCheck
  alias OpsCenter.Monitoring.ObjectStoreProbe
  alias OpsCenter.Monitoring.Rules.ObjectStoreDegraded

  @env %{
    "OBJECT_STORE_BASE_URL" => "https://example-app.region-b.objects.example.com",
    "OBJECT_STORE_DE_BASE_URL" => "https://example-app-de.region-a.objects.example.com",
    "OBJECT_STORE_ACCESS_KEY" => "AK",
    "OBJECT_STORE_SECRET_KEY" => "SK"
  }

  describe "targets" do
    test "virtual-hosted and path-style URLs; a bare region endpoint names no bucket" do
      assert {:ok,
              %{
                bucket: "example-app-de",
                region: "region-a",
                url: "https://example-app-de.region-a.objects.example.com/"
              }} =
               ObjectStoreProbe.parse_url("https://example-app-de.region-a.objects.example.com")

      assert {:ok, %{bucket: "b", region: "region-c", url: "https://region-c.objects.example.com/b/"}} =
               ObjectStoreProbe.parse_url("https://region-c.objects.example.com/b")

      assert :error = ObjectStoreProbe.parse_url("https://region-a.example.com")
      assert :error = ObjectStoreProbe.parse_url("not a url")
    end

    test "every *_BASE_URL becomes a target; prefixed keys win over the shared pair" do
      env =
        Map.merge(@env, %{
          "OBJECT_STORE_DE_ACCESS_KEY" => "AK-DE",
          "OBJECT_STORE_DE_SECRET_KEY" => "SK-DE"
        })

      assert [
               %{env_var: "OBJECT_STORE_BASE_URL", bucket: "example-app", access_key: "AK"},
               %{
                 env_var: "OBJECT_STORE_DE_BASE_URL",
                 bucket: "example-app-de",
                 access_key: "AK-DE",
                 secret_key: "SK-DE"
               }
             ] = ObjectStoreProbe.build_targets("example_app", env)
    end

    test "no credentials, no target" do
      assert [] =
               ObjectStoreProbe.build_targets("p", Map.take(@env, ["OBJECT_STORE_DE_BASE_URL"]))
    end
  end

  describe "classify" do
    test "2xx fast is ok, slow 2xx counts as a failure, 4xx is auth, 5xx and transport are provider" do
      assert %{class: :ok} = ObjectStoreProbe.classify({:ok, %Req.Response{status: 200}}, 120)

      assert %{class: :slow} =
               ObjectStoreProbe.classify({:ok, %Req.Response{status: 200}}, 12_000)

      assert %{class: :auth, http_status: 403} =
               ObjectStoreProbe.classify({:ok, %Req.Response{status: 403}}, 50)

      assert %{class: :provider, http_status: 504} =
               ObjectStoreProbe.classify({:ok, %Req.Response{status: 504}}, 60_000)

      assert %{class: :provider, error: ":timeout"} =
               ObjectStoreProbe.classify({:error, %Req.TransportError{reason: :timeout}}, 15_000)
    end
  end

  describe "end to end: probe → rows → rule" do
    setup do
      targets = ObjectStoreProbe.build_targets("example_app", @env)
      %{targets: targets}
    end

    defp plug(de_response) do
      fn conn ->
        # a signed, read-only ListObjectsV2
        assert conn.method == "GET"

        assert Plug.Conn.Query.decode(conn.query_string) == %{
                 "list-type" => "2",
                 "max-keys" => "1"
               }

        assert [auth] = Plug.Conn.get_req_header(conn, "authorization")
        assert auth =~ "AWS4-HMAC-SHA256"

        if String.starts_with?(conn.host, "example-app-de.") do
          de_response.(conn)
        else
          Plug.Conn.send_resp(conn, 200, "<ListBucketResult/>")
        end
      end
    end

    defp findings, do: ObjectStoreDegraded.findings(HealthCheck.list!(authorize?: false), DateTime.utc_now())

    test "a 504 bucket fires after three samples; the healthy one never does", %{targets: targets} do
      p = plug(&Plug.Conn.send_resp(&1, 504, "Gateway Timeout"))

      ObjectStoreProbe.run_targets(targets, plug: p)
      ObjectStoreProbe.run_targets(targets, plug: p)
      assert findings() == []

      ObjectStoreProbe.run_targets(targets, plug: p)

      assert [f] = findings()
      assert f.scope_key == "example_app/example-app-de"
      assert f.severity == :critical
      assert f.project == "example_app"
      assert f.message =~ "example-app-de (region-a)"
      assert f.message =~ "HTTP 504"
      assert f.message =~ "other buckets are healthy: example-app (region-b)"
      assert f.metadata["consecutive_failures"] == 3
      assert is_binary(f.metadata["failing_since"])

      # One good read resets the counter, and the finding goes away.
      ObjectStoreProbe.run_targets(targets, plug: plug(&Plug.Conn.send_resp(&1, 200, "")))
      assert findings() == []
    end

    test "a timing-out bucket fires too", %{targets: targets} do
      p = plug(&Req.Test.transport_error(&1, :timeout))
      for _ <- 1..3, do: ObjectStoreProbe.run_targets(targets, plug: p)

      assert [%{severity: :critical} = f] = findings()
      assert f.metadata["class"] == "provider"
      assert f.metadata["error"] =~ "timeout"
    end

    test "a 403 is ours: warning, not critical", %{targets: targets} do
      p = plug(&Plug.Conn.send_resp(&1, 403, "AccessDenied"))
      for _ <- 1..3, do: ObjectStoreProbe.run_targets(targets, plug: p)

      assert [%{severity: :warning}] = findings()
    end
  end

  describe "rule" do
    test "a stale row is skipped, not failed" do
      old = DateTime.shift(DateTime.utc_now(), hour: -1)

      row = %{
        probe_id: "object-store:p:b",
        checked_at: old,
        metadata: %{
          "project" => "p",
          "bucket" => "b",
          "class" => "provider",
          "consecutive_failures" => 9
        }
      }

      assert ObjectStoreDegraded.findings([row], DateTime.utc_now()) == []

      assert [_] =
               ObjectStoreDegraded.findings(
                 [%{row | checked_at: DateTime.utc_now()}],
                 DateTime.utc_now()
               )
    end

    test "rows that are not object-store probes are ignored" do
      row = %{
        probe_id: nil,
        checked_at: DateTime.utc_now(),
        metadata: %{"consecutive_failures" => 5}
      }

      assert ObjectStoreDegraded.findings([row], DateTime.utc_now()) == []
    end
  end
end
