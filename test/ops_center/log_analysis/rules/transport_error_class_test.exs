defmodule OpsCenter.LogAnalysis.Rules.TransportErrorClassTest do
  @moduledoc """
  B-2491: per-class transport errors, warning level included. The third_app outage of
  2026-11-04 logged `reason: :nxdomain` as WARNINGS on both replicas for 3 days
  19 hours and no rule saw it.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.LogAnalysis.Rules.TransportErrorClass, as: Rule

  defp line(service, host, msg, level \\ "warning"),
    do: %{"service" => service, "host" => host, "_msg" => msg, "level" => level}

  @sce_s4 "third_app_ad8dc0cc1df2@172.20.4.113"
  @sce_s5 "third_app_ad8dc0cc1df2@172.20.5.129"

  test "classifies Erlang transport reasons and OS messages" do
    assert Rule.classify("ModelRouter: failed to fetch models: %Req.TransportError{reason: :nxdomain}") == "nxdomain"

    assert Rule.classify("Polars Error: parquet: underlying IO error: No space left on device (os error 28)") == "enospc"

    assert Rule.classify("%Mint.TransportError{reason: :econnrefused}") == "econnrefused"
    assert Rule.classify("tcp recv: connection reset by peer") == "econnreset"
    assert Rule.classify("%Req.TransportError{reason: :timeout}") == "etimedout"
    assert Rule.classify("open /mnt/scratch/x: permission denied") == "eacces"
    assert Rule.classify("ObjectStore: download failed — HTTP 404") == nil

    # 2026-11-05 region-a object storage.
    assert Rule.classify(
             "Error performing GET https://backups.s3.example.com/x/_delta_log/_last_checkpoint in 60.008s - Server returned non-2xx status code: 504 Gateway Timeout: <Code>GatewayTimeout</Code>"
           ) == "gateway_timeout"

    assert Rule.classify("upstream said 502 Bad Gateway") == "gateway_timeout"
  end

  test "the third_app shape: one finding per (service, class), with both replicas, flagged as warnings" do
    entries = [
      line(
        "third_app",
        @sce_s4,
        "ModelRouter: failed to fetch models: %Req.TransportError{reason: :nxdomain}"
      ),
      line(
        "third_app",
        @sce_s5,
        "ModelRouter: failed to fetch models: %Req.TransportError{reason: :nxdomain}"
      ),
      line(
        "third_app",
        @sce_s5,
        "OpenAI Costs API request failed: %Req.TransportError{reason: :nxdomain}"
      )
    ]

    assert [finding] = Rule.detect(entries)
    assert finding.scope_key == "third_app/nxdomain"
    assert finding.severity == :warning
    assert finding.metadata["error_class"] == "nxdomain"
    assert finding.metadata["hosts"] == [@sce_s4, @sce_s5]
    assert finding.metadata["replicas"] == 2
    assert finding.message =~ "(logged as warnings)"
  end

  test "different classes and services are different findings; a single line is not one" do
    entries = [
      line("example_app", "example_app_x@172.20.4.161", "No space left on device", "error"),
      line("example_app", "example_app_x@172.20.4.161", "No space left on device", "error"),
      line(
        "example_app",
        "example_app_x@172.20.4.161",
        "%Req.TransportError{reason: :nxdomain}",
        "warning"
      ),
      line("blog", "blog_x@172.20.4.100", "%Req.TransportError{reason: :nxdomain}")
    ]

    assert [%{scope_key: "example_app/enospc", metadata: %{"replicas" => 1}}] =
             Rule.detect(entries)
  end

  test "a line seen twice (app shipper node@ip + host syslog bare ip) is ONE replica" do
    entries = [
      line("third_app", @sce_s4, "%Req.TransportError{reason: :nxdomain}"),
      line(
        "third_app",
        "172.20.4.113",
        "%Req.TransportError{reason: :nxdomain}"
      ),
      line("third_app", @sce_s5, "%Req.TransportError{reason: :nxdomain}"),
      line("third_app", "172.20.5.129", "%Req.TransportError{reason: :nxdomain}")
    ]

    assert [%{metadata: %{"hosts" => [@sce_s4, @sce_s5], "replicas" => 2}}] = Rule.detect(entries)
  end

  test "covers every class of every service it saw, so a stopped class can resolve" do
    scopes = Rule.scopes([line("third_app", @sce_s4, "x")])

    assert "third_app/nxdomain" in scopes
    assert "third_app/enospc" in scopes
    assert length(scopes) == length(Rule.classes())
  end
end
