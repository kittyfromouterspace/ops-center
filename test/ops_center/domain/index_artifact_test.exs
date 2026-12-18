defmodule OpsCenter.Domain.IndexArtifactTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.IndexArtifact

  test "create defaults slug to meilisearch and round-trips via for_hash" do
    {:ok, a} =
      IndexArtifact.create(%{artifact_hash: "abc123", present_on_servers: ["server1"]},
        authorize?: false
      )

    assert a.slug == "meilisearch"
    assert a.present_on_servers == ["server1"]

    {:ok, found} = IndexArtifact.for_hash("abc123", authorize?: false)
    assert found.id == a.id
  end

  test "mark_present_on appends a server, idempotently (no duplicates)" do
    {:ok, a} =
      IndexArtifact.create(%{artifact_hash: "h1", present_on_servers: ["server1"]},
        authorize?: false
      )

    {:ok, a} = IndexArtifact.mark_present_on(a, %{server_name: "server2"}, authorize?: false)
    assert Enum.sort(a.present_on_servers) == ["server1", "server2"]

    {:ok, a} = IndexArtifact.mark_present_on(a, %{server_name: "server2"}, authorize?: false)
    assert Enum.sort(a.present_on_servers) == ["server1", "server2"]
  end

  test "unique_hash prevents duplicate rows for the same snapshot (content-addressed)" do
    {:ok, _} = IndexArtifact.create(%{artifact_hash: "dup"}, authorize?: false)
    assert {:error, _} = IndexArtifact.create(%{artifact_hash: "dup"}, authorize?: false)
  end

  test "backfill_metadata fills nil size_bytes/cut_at" do
    {:ok, a} = IndexArtifact.create(%{artifact_hash: "bf1"}, authorize?: false)
    assert is_nil(a.size_bytes) and is_nil(a.cut_at)

    cut_at = ~U[2026-06-07 03:36:00.000000Z]

    {:ok, a} =
      IndexArtifact.backfill_metadata(a, %{size_bytes: 1_254_746_695, cut_at: cut_at}, authorize?: false)

    assert a.size_bytes == 1_254_746_695
    assert a.cut_at == cut_at
  end

  test "backfill_metadata never overwrites a non-nil value (immutable file — first record wins)" do
    cut_at = ~U[2026-06-07 03:36:00.000000Z]

    {:ok, a} =
      IndexArtifact.create(%{artifact_hash: "bf2", size_bytes: 100, cut_at: cut_at},
        authorize?: false
      )

    {:ok, a} =
      IndexArtifact.backfill_metadata(
        a,
        %{size_bytes: 999, cut_at: ~U[2027-01-01 00:00:00.000000Z]},
        authorize?: false
      )

    assert a.size_bytes == 100
    assert a.cut_at == cut_at
  end
end
