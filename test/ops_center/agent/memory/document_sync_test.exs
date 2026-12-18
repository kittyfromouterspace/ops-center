defmodule OpsCenter.Agent.Memory.DocumentSyncTest do
  @moduledoc """
  B-300: DocumentSync now syncs allow-listed files into `Planning.Document` ROWS
  (the row's after-action drives the single memory path), not directly into
  Recollect. These tests assert the files→rows behaviour; the rows→memory hop is
  the DocumentMemoryWorker's concern (B-294/B-295).
  """
  use OpsCenter.DataCase, async: false

  import Ecto.Query

  alias OpsCenter.Agent.Memory.DocumentSync
  alias OpsCenter.Planning.Document

  describe "configured_sources/0" do
    test "returns only configured operational markdown paths" do
      sources = DocumentSync.configured_sources()

      assert "docs/manifest.md" in sources
      assert "docs/playbook/01-hard-rules.md" in sources
      assert Enum.all?(sources, &DocumentSync.allowed_path?/1)
      refute "mix.exs" in sources
    end
  end

  describe "sync_paths/2" do
    test "upserts a Planning.Document row and skips unchanged content on re-run" do
      path = "docs/manifest.md"

      assert %{scanned: 1, ingested: 1, unchanged: 0, failed: 0} =
               DocumentSync.sync_paths([path])

      assert {:ok, doc} = Document.by_path(path, authorize?: false)
      assert doc.category == "manifest"
      assert doc.repo == "ops_center"
      assert is_binary(doc.body) and doc.body != ""

      # Re-run with the same file content → no row churn, no memory re-enqueue.
      assert %{scanned: 1, ingested: 0, unchanged: 1, failed: 0} =
               DocumentSync.sync_paths([path])
    end

    test "upserting a row enqueues the memory-sync worker (files→rows→memory)" do
      DocumentSync.sync_paths(["docs/manifest.md"])

      assert Repo.exists?(
               from(j in "oban_jobs",
                 where: j.worker == "OpsCenter.Planning.DocumentMemoryWorker"
               )
             )
    end

    test "rejects paths outside the allow-list" do
      assert %{scanned: 0, skipped: 1, failed: 0} =
               DocumentSync.sync_paths(["mix.exs"])

      assert Repo.aggregate(Document, :count) == 0
    end

    test "redacts token-like assignments before storing the row" do
      path = "docs/operational-knowledge/zzz-redaction-test.md"

      try do
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "# Redaction Test\n\napi_token = super-secret-token-value\n")

        assert %{scanned: 1, ingested: 1, failed: 0} = DocumentSync.sync_paths([path])

        assert {:ok, doc} = Document.by_path(path, authorize?: false)
        refute doc.body =~ "super-secret-token-value"
        assert doc.body =~ "api_token = [REDACTED]"
      after
        File.rm(path)
        File.rmdir(Path.dirname(path))
      end
    end
  end
end
