defmodule OpsCenter.Planning.DocumentTest do
  @moduledoc "B-295: planning documents as editable, revisioned, role-gated rows."
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import Ecto.Query

  alias OpsCenter.Agent.Memory.DocumentSync
  alias OpsCenter.Planning.Document
  alias OpsCenter.Planning.DocumentMemoryWorker
  alias OpsCenter.Planning.DocumentRevision
  alias OpsCenter.Repo
  alias Recollect.Schema.Document, as: RecollectDocument

  @admin %{platform_role: :admin, id: "22222222-2222-2222-2222-222222222222"}
  @user %{platform_role: :user}

  defp doc!(path, body) do
    {:ok, doc} =
      Document.upsert(path, %{path: path, category: "playbook", title: "T", body: body}, authorize?: false)

    doc
  end

  describe "upsert (importer) + by_path" do
    test "idempotent on path; second upsert replaces, never duplicates" do
      doc!("docs/playbook/01.md", "v1")
      doc!("docs/playbook/01.md", "v2")

      {:ok, found} = Document.by_path("docs/playbook/01.md", authorize?: false)
      assert found.body == "v2"
      assert Repo.aggregate(from(d in "planning_documents"), :count) == 1
    end
  end

  describe "revisioning" do
    test "an update snapshots the prior body into a DocumentRevision" do
      doc = doc!("docs/playbook/02.md", "original body")

      {:ok, _updated} =
        Document.update(doc, %{body: "edited body"}, actor: @admin)

      {:ok, revs} = DocumentRevision.for_document(doc.id, authorize?: false)
      assert [%{prior_body: "original body", actor_id: actor_id}] = revs
      assert actor_id == @admin.id

      # upsert (import) does NOT snapshot — only interactive updates do.
      Document.upsert(doc.path, %{path: doc.path, title: "T", body: "reimport"}, authorize?: false)

      {:ok, revs2} = DocumentRevision.for_document(doc.id, authorize?: false)
      assert length(revs2) == 1
    end
  end

  describe "role gate (decision #5 — even the playbook is admin-write)" do
    test "admin edits; user reads but cannot write" do
      doc = doc!("docs/playbook/03.md", "body")

      assert {:ok, _} = Document.by_path(doc.path, actor: @user)
      assert {:error, %Ash.Error.Forbidden{}} = Document.update(doc, %{body: "x"}, actor: @user)
      assert {:ok, _} = Document.update(doc, %{body: "x"}, actor: @admin)
    end
  end

  describe "secret-redaction on write" do
    test "rejects a body that looks like it carries a token" do
      assert {:error, %Ash.Error.Invalid{}} =
               Document.create(
                 %{path: "docs/x.md", title: "T", body: "api_token=sk-live-zzz"},
                 actor: @admin
               )
    end
  end

  describe "search" do
    test "free-text + category facet" do
      doc!("docs/playbook/04.md", "fencing rules")

      {:ok, _} =
        Document.upsert(
          "docs/operational-knowledge/x.md",
          %{
            path: "docs/operational-knowledge/x.md",
            category: "operational-knowledge",
            title: "T",
            body: "recovery recipe"
          },
          authorize?: false
        )

      {:ok, hits} = Document.search(%{query: "fencing"}, authorize?: false)
      assert Enum.map(hits, & &1.path) == ["docs/playbook/04.md"]

      {:ok, hits} = Document.search(%{category: "operational-knowledge"}, authorize?: false)
      assert Enum.map(hits, & &1.path) == ["docs/operational-knowledge/x.md"]
    end
  end

  describe "memory sync" do
    test "a write enqueues a sync that ingests under DocumentSync's source id" do
      doc = doc!("docs/playbook/05.md", "the fence")

      assert_enqueued(worker: DocumentMemoryWorker, args: %{document_id: doc.id})
      assert :ok = DocumentMemoryWorker.perform(%Oban.Job{args: %{"document_id" => doc.id}})

      sid = DocumentSync.source_id(doc.path)
      assert Repo.one(from(d in RecollectDocument, where: d.source_id == ^sid))
    end
  end
end
