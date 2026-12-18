defmodule OpsCenter.Agent.MemoryTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.ContextBuilder
  alias OpsCenter.Agent.Memory

  describe "remember/search/format_context" do
    test "stores an operational learning and formats it from search results" do
      content =
        "Firecracker v1.8 rejects underscores in instance IDs; use hyphenated IDs like ops-center-current."

      embedding_config = Application.get_env(:recollect, :embedding)

      Application.put_env(:recollect, :embedding,
        provider: nil,
        credentials_fn: fn -> :disabled end
      )

      entry =
        try do
          assert {:ok, entry} =
                   Memory.remember(content,
                     entry_type: "observation",
                     source: "system",
                     tags: ["incident", "firecracker"],
                     metadata: %{source: "test"}
                   )

          entry
        after
          Application.put_env(:recollect, :embedding, embedding_config)
        end

      assert entry.owner_id == ContextBuilder.agent_owner_id()
      assert entry.scope_id == ContextBuilder.agent_scope_id()

      assert {:ok, 1} =
               Recollect.Maintenance.Reembed.run(
                 tables: ["recollect_entries"],
                 embedding_fn: &test_embedding/1
               )

      assert {:ok, context_pack} =
               Memory.search("why should firecracker instance ids avoid underscores?",
                 tier: :lightweight,
                 min_score: -1.0,
                 limit: 3
               )

      formatted = Memory.format_context(context_pack)

      assert formatted =~ "Relevant Knowledge"
      assert formatted =~ "Firecracker"
      assert formatted =~ "underscores"
    end
  end

  describe "status/0" do
    test "returns migration and count state without exposing credentials" do
      assert %{migrated?: true, entry_count: 0, document_count: 0} = Memory.status()
    end
  end

  describe "secret guardrails" do
    test "rejects memory content that looks like secret plaintext" do
      assert {:error, :possible_secret} = Memory.remember("api_key = abc123")
    end
  end

  defp test_embedding(content) do
    {:ok, embedding} = OpsCenter.Support.RecollectEmbeddingProvider.embed(content, [])
    {:ok, embedding, "ops-center-test-embedding-1536"}
  end
end
