defmodule OpsCenter.Domain.IndexReplicaStateTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.IndexReplicaState

  test "upsert is one-row-per-server (unique_server identity)" do
    {:ok, a} =
      IndexReplicaState.upsert(
        %{
          server_name: "server1",
          doc_count: 100,
          is_indexing: true,
          observed_at: DateTime.utc_now()
        },
        authorize?: false
      )

    {:ok, b} =
      IndexReplicaState.upsert(
        %{
          server_name: "server1",
          doc_count: 250,
          is_indexing: false,
          observed_at: DateTime.utc_now()
        },
        authorize?: false
      )

    assert a.id == b.id
    assert b.doc_count == 250
    refute b.is_indexing

    {:ok, rows} = IndexReplicaState.list(authorize?: false)
    assert length(rows) == 1
  end

  test "accepts every topology role — including the B-454 transport roles" do
    # Regression: the one_of constraint only allowed the retired B-195 roles, so
    # MeilisearchSyncCheck's :serving/:build upserts failed and the rows froze at
    # their pre-deploy values for a day (caught live 2026-07-04).
    for {server, role} <- [
          {"server4", :serving},
          {"server6", :build},
          {"server7", :standalone},
          {"server8", :primary},
          {"server9", :replica}
        ] do
      assert {:ok, row} =
               IndexReplicaState.upsert(
                 %{
                   server_name: server,
                   doc_count: 1,
                   is_indexing: false,
                   observed_at: DateTime.utc_now(),
                   meili_role: role,
                   received_hwm: "1783146160304",
                   adopted_hwm: "1783146160304"
                 },
                 authorize?: false
               )

      assert row.meili_role == role
      assert row.adopted_hwm == "1783146160304"
    end
  end
end
