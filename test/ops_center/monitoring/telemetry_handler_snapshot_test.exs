defmodule OpsCenter.Monitoring.TelemetryHandlerSnapshotTest do
  @moduledoc """
  B-094: the `[:fusebox, :meilisearch_snapshot, :published]` event must land a
  complete `IndexArtifact` row — origin + verified-peer presence, size_bytes,
  cut_at. Before 2026-06-07 the event carried only the hash and the origin
  node, leaving rows with null metadata and single-host presence even when
  distribution had verified on the peer (the `827bccfb` artifact).

  Telemetry handlers run in the calling process, so the DB sandbox applies.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.IndexArtifact
  alias OpsCenter.Monitoring.TelemetryHandler

  setup do
    case Process.whereis(TelemetryHandler) do
      nil -> {:ok, _} = TelemetryHandler.start_link([])
      _pid -> :ok
    end

    # server_for_fusebox_node maps via FirecrackerManager config, which is
    # prod-only in runtime.exs — provide the production-shaped mapping here.
    fm = OpsCenter.Infrastructure.FirecrackerManager
    prev = Application.get_env(:ops_center, fm, [])

    Application.put_env(
      :ops_center,
      fm,
      Keyword.merge(prev,
        hosts: %{"server1" => "172.20.1.1", "server2" => "172.20.2.1"},
        fusebox_mgmt_ips: %{"server1" => "10.80.1.1", "server2" => "10.80.2.1"}
      )
    )

    on_exit(fn -> Application.put_env(:ops_center, fm, prev) end)

    :ok
  end

  test "records origin + verified peers, size_bytes and cut_at" do
    :telemetry.execute(
      [:fusebox, :meilisearch_snapshot, :published],
      %{peers_total: 1, peers_ok: 1, size_bytes: 1_254_746_695},
      %{
        node: :"fusebox@10.80.2.1",
        artifact_hash: "snaphash-full",
        cut_at: "2026-06-07T03:36:00Z",
        peers_ok_nodes: ["fusebox@10.80.1.1"]
      }
    )

    {:ok, row} = IndexArtifact.for_hash("snaphash-full", authorize?: false)
    assert Enum.sort(row.present_on_servers) == ["server1", "server2"]
    assert row.size_bytes == 1_254_746_695
    assert DateTime.compare(row.cut_at, ~U[2026-06-07 03:36:00Z]) == :eq
  end

  test "re-publish appends peer presence and backfills nil metadata on an existing row" do
    # First publish from an old fusebox (no size/cut_at/peers — pre-2026-06-07 shape).
    :telemetry.execute(
      [:fusebox, :meilisearch_snapshot, :published],
      %{peers_total: 0, peers_ok: 0},
      %{node: :"fusebox@10.80.2.1", artifact_hash: "snaphash-old"}
    )

    {:ok, row} = IndexArtifact.for_hash("snaphash-old", authorize?: false)
    assert row.present_on_servers == ["server2"]
    assert is_nil(row.size_bytes) and is_nil(row.cut_at)

    # Publisher retries next tick (distribution incomplete) — now with the
    # enriched event. Presence appends; metadata backfills.
    :telemetry.execute(
      [:fusebox, :meilisearch_snapshot, :published],
      %{peers_total: 1, peers_ok: 1, size_bytes: 42},
      %{
        node: :"fusebox@10.80.2.1",
        artifact_hash: "snaphash-old",
        cut_at: "2026-06-06T03:35:00Z",
        peers_ok_nodes: ["fusebox@10.80.1.1"]
      }
    )

    {:ok, row} = IndexArtifact.for_hash("snaphash-old", authorize?: false)
    assert Enum.sort(row.present_on_servers) == ["server1", "server2"]
    assert row.size_bytes == 42
    assert DateTime.compare(row.cut_at, ~U[2026-06-06 03:35:00Z]) == :eq
  end

  test "string-key metadata (HTTP round-trip via TelemetryForwarder) is handled" do
    :telemetry.execute(
      [:fusebox, :meilisearch_snapshot, :published],
      %{"peers_total" => 1, "peers_ok" => 1, "size_bytes" => 7},
      %{
        "node" => "fusebox@10.80.1.1",
        "artifact_hash" => "snaphash-string",
        "cut_at" => "2026-06-07T03:36:00Z",
        "peers_ok_nodes" => ["fusebox@10.80.2.1"]
      }
    )

    {:ok, row} = IndexArtifact.for_hash("snaphash-string", authorize?: false)
    assert Enum.sort(row.present_on_servers) == ["server1", "server2"]
    assert row.size_bytes == 7
  end
end
