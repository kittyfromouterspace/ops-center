defmodule OpsCenter.Agent.Memory.RetrieverTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Memory
  alias OpsCenter.Agent.Memory.Retriever

  test "retrieves lightweight memory with formatted context and source summaries" do
    assert {:ok, _entry} =
             Memory.remember_once(
               "Cron sitemap_refresh failures after deploy usually mean scheduler state drift; inspect scheduler logs and recent deploys.",
               source_id: "test:cron:scheduler-drift",
               entry_type: "outcome",
               source: "system",
               metadata: %{
                 "source_type" => "log_finding",
                 "source_link" => "/log-analysis?id=test-finding",
                 "tags" => ["outcome", "finding:cron_not_run", "project:example_app"]
               }
             )

    assert {:ok, _count} =
             Recollect.Maintenance.Reembed.run(
               tables: ["recollect_entries"],
               embedding_fn: &test_embedding/1
             )

    result = Retriever.for_chat("Why is sitemap_refresh cron failing?", "recent cron warning")

    assert result.formatted =~ "## Retrieved Operational Memory"
    assert result.formatted =~ "sitemap_refresh"
    assert [%{kind: :entry, source_id: "test:cron:scheduler-drift"} | _] = result.sources
  end

  defp test_embedding(content) do
    {:ok, embedding} = OpsCenter.Support.RecollectEmbeddingProvider.embed(content, [])
    {:ok, embedding, "ops-center-test-embedding-1536"}
  end
end
