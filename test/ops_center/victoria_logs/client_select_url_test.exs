defmodule OpsCenter.VictoriaLogs.ClientSelectUrlTest do
  use ExUnit.Case, async: true

  alias OpsCenter.VictoriaLogs.Client

  # B-3079: :9428 is the insert-only frontend every guest ships to; select
  # lives only on the store's authenticated :9429. Every configured endpoint
  # (VICTORIALOGS_URL, the peer and remote endpoints, server_url/1) is an
  # ingest URL, so select_url/2 is what keeps reads off the open listener.

  test "an ingest URL maps to the store's select port" do
    assert Client.select_url("http://172.20.5.1:9428", 9429) == "http://172.20.5.1:9429"
  end

  test "server_url/1 output maps to the select listener" do
    assert "server4" |> Client.server_url() |> Client.select_url(9429) ==
             "http://172.20.4.1:9429"
  end

  test "a nil select port (auth not configured) leaves the URL alone" do
    assert Client.select_url("http://172.20.5.1:9428", nil) == "http://172.20.5.1:9428"
  end

  test "a URL on any other port is left alone" do
    assert Client.select_url("http://10.0.0.1:19428", 9429) == "http://10.0.0.1:19428"
    assert Client.select_url("http://127.0.0.1:9429", 9429) == "http://127.0.0.1:9429"
  end
end
