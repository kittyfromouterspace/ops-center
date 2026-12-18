defmodule OpsCenter.Planning.SeedTest do
  @moduledoc """
  B-295 deploy backfill: seed documents from the compile-baked corpus (no
  files). Backlog markdown seeding was deleted in B-4728 — tickets are
  DB-native (MCP/UI) only.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Planning.Document
  alias OpsCenter.Planning.Seed
  alias OpsCenter.Planning.SeedWorker

  test "the document corpus is baked into the release" do
    assert length(Seed.baked_doc_paths()) > 50
    assert "docs/playbook/01-hard-rules.md" in Seed.baked_doc_paths()
  end

  test "seed_all upserts documents and is idempotent" do
    %{documents: d1} = Seed.seed_all()
    assert d1.failed == 0 and d1.seeded > 50

    {:ok, docs} = Document.list(authorize?: false)
    n_docs = length(docs)

    # Re-running changes nothing (upsert on path).
    Seed.seed_all()
    {:ok, docs2} = Document.list(authorize?: false)
    assert length(docs2) == n_docs

    {:ok, playbook} = Document.by_path("docs/playbook/01-hard-rules.md", authorize?: false)
    assert playbook.title =~ "Hard"
  end

  test "SeedWorker runs the seed (the prod trigger)" do
    assert :ok = SeedWorker.perform(%Oban.Job{args: %{}})

    assert {:ok, _doc} =
             Document.by_path("docs/playbook/01-hard-rules.md", authorize?: false)
  end
end
