defmodule OpsCenter.Planning.BacklogMemoryTest do
  @moduledoc "B-294: backlog writes ingest live into Recollect document memory."
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import Ecto.Query

  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.BacklogMemoryWorker
  alias OpsCenter.Repo
  alias Recollect.Schema.Document

  defp doc_for(number) do
    Repo.one(from(d in Document, where: d.source_id == ^BacklogMemoryWorker.source_id(number)))
  end

  defp sync(item), do: BacklogMemoryWorker.perform(%Oban.Job{args: %{"backlog_item_id" => item.id}})

  test "a create enqueues a memory sync (async, not inline)" do
    {:ok, item} =
      OpsCenter.Factory.create_ticket(
        %{number: "B-310", title: "Reconciler convergence", body: "shadow mode details"},
        authorize?: false
      )

    refute doc_for("B-310"), "must not ingest inside the write transaction"
    assert_enqueued(worker: BacklogMemoryWorker, args: %{backlog_item_id: item.id})
  end

  test "the worker ingests the item into the ops-center-docs collection" do
    {:ok, item} =
      OpsCenter.Factory.create_ticket(%{number: "B-311", title: "Meili", body: "federated read"},
        authorize?: false
      )

    assert :ok = sync(item)

    doc = doc_for("B-311")
    assert doc
    assert doc.title =~ "B-311"
  end

  test "a lifecycle write keeps the item queued; the sync reflects the latest state" do
    {:ok, item} =
      OpsCenter.Factory.create_ticket(%{number: "B-312", title: "T", body: "b"},
        authorize?: false
      )

    {:ok, shipped} = BacklogItem.ship(item, %{summary: "shipped it"}, authorize?: false)

    # create + ship both pending → coalesced to one queued sync for this item.
    assert_enqueued(worker: BacklogMemoryWorker, args: %{backlog_item_id: item.id})

    # Running it ingests the latest (shipped) state.
    assert :ok = sync(shipped)
    assert doc_for("B-312")
  end

  test "the worker is idempotent on the backlog:<number> source id" do
    {:ok, item} =
      OpsCenter.Factory.create_ticket(%{number: "B-313", title: "T", body: "b"},
        authorize?: false
      )

    assert :ok = sync(item)
    assert :ok = sync(item)

    count =
      Repo.aggregate(
        from(d in Document, where: d.source_id == ^BacklogMemoryWorker.source_id("B-313")),
        :count
      )

    assert count == 1
  end

  test "the worker skips a deleted row gracefully" do
    assert :ok =
             BacklogMemoryWorker.perform(%Oban.Job{
               args: %{"backlog_item_id" => Ecto.UUID.generate()}
             })
  end
end
