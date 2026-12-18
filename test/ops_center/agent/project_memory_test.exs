defmodule OpsCenter.Agent.ProjectMemoryTest do
  use OpsCenter.DataCase, async: false

  import Ecto.Query

  alias OpsCenter.Agent.ContextBuilder
  alias OpsCenter.Agent.Memory
  alias OpsCenter.Factory

  describe "remember_for_project/3" do
    test "scopes a memory to the project and stamps authorship" do
      project = new_project()

      entry =
        with_embedding_disabled(fn ->
          assert {:ok, entry} =
                   Memory.remember_for_project(
                     "The reconciler stays in shadow mode until the operator flips :authoritative.",
                     project.slug,
                     author: "info@example.org",
                     agent: "claude_code",
                     tags: ["reconciler"]
                   )

          entry
        end)

      assert entry.scope_id == project.id
      assert entry.owner_id == ContextBuilder.agent_owner_id()
      assert entry.metadata["project"] == project.slug
      assert entry.metadata["author"] == "info@example.org"
      assert entry.metadata["agent"] == "claude_code"
    end

    test "shared slug writes to the cross-team scope" do
      entry =
        with_embedding_disabled(fn ->
          assert {:ok, entry} =
                   Memory.remember_for_project(
                     "Always URL-encode the DB password slash as %2F.",
                     Memory.shared_slug()
                   )

          entry
        end)

      assert entry.scope_id
      assert entry.metadata["project"] == Memory.shared_slug()
    end

    test "rejects secret-bearing content" do
      project = new_project()

      assert {:error, :possible_secret} =
               Memory.remember_for_project("api_key = abc123", project.slug)
    end

    test "unknown project is a clean error" do
      assert {:error, :unknown_project} =
               Memory.remember_for_project("anything", "does-not-exist")
    end
  end

  describe "search_for_project/3" do
    test "returns project memories plus the shared cross-team pool" do
      project = new_project()

      with_embedding_disabled(fn ->
        {:ok, _} =
          Memory.remember_for_project(
            "Project widget uses the gronk cache for session tokens.",
            project.slug
          )

        {:ok, _} =
          Memory.remember_for_project(
            "Team rule: gronk cache entries expire after thirty minutes.",
            Memory.shared_slug()
          )
      end)

      assert {:ok, _count} =
               Recollect.Maintenance.Reembed.run(
                 tables: ["recollect_entries"],
                 embedding_fn: &test_embedding/1
               )

      assert {:ok, pack} =
               Memory.search_for_project("what do we know about the gronk cache?", project.slug,
                 tier: :lightweight,
                 min_score: -1.0,
                 limit: 10
               )

      formatted = Memory.format_context(pack)
      assert formatted =~ "gronk cache"
      # both the project-scoped and the shared memory surface
      assert formatted =~ "session tokens"
      assert formatted =~ "thirty minutes"
    end

    test "unknown project is a clean error" do
      assert {:error, :unknown_project} = Memory.search_for_project("q", "nope")
    end
  end

  describe "stage_for_project/3 + sleep_project/2 (working memory → sleep)" do
    test "distills staged working memory into permanent project memory and flushes" do
      project = new_project()

      with_embedding_disabled(fn ->
        {:ok, _} =
          Memory.stage_for_project("raw note one about widgets", project.slug, importance: 0.2)

        {:ok, _} =
          Memory.stage_for_project("raw note two about widgets", project.slug, importance: 0.1)

        # Custom distiller stands in for the LLM: collapse the batch to one memory.
        distiller = fn candidates, _opts ->
          [
            %{
              content: "Widgets are configured via the gronk layer (#{length(candidates)} notes).",
              tags: ["widgets"]
            }
          ]
        end

        assert {:ok, result} = Memory.sleep_project(project.slug, distiller: distiller)
        assert result.candidates == 2
        assert result.distilled == 1
        assert result.promoted == 1
        assert result.flushed == 2
      end)

      entries =
        Recollect.Config.repo().all(
          from(e in Recollect.Schema.Entry,
            where: e.scope_id == ^project.id and e.entry_type != "archived"
          )
        )

      assert [entry] = entries
      assert entry.content =~ "gronk layer"
      assert entry.metadata["project"] == project.slug
      assert entry.metadata["origin"] == "sleep"
    end

    test "staging rejects secret-bearing content before it enters the buffer" do
      project = new_project()

      assert {:error, :possible_secret} =
               Memory.stage_for_project("api_key = abc123", project.slug)
    end
  end

  defp new_project do
    Factory.create!(:project, %{slug: "memtest-#{System.unique_integer([:positive])}"})
  end

  # Writes embed asynchronously via the configured provider; disable it around
  # writes so embeddings are produced deterministically by `Reembed.run/1` before
  # search (mirrors OpsCenter.Agent.MemoryTest).
  defp with_embedding_disabled(fun) do
    embedding_config = Application.get_env(:recollect, :embedding)

    Application.put_env(:recollect, :embedding,
      provider: nil,
      credentials_fn: fn -> :disabled end
    )

    try do
      fun.()
    after
      Application.put_env(:recollect, :embedding, embedding_config)
    end
  end

  defp test_embedding(content) do
    {:ok, embedding} = OpsCenter.Support.RecollectEmbeddingProvider.embed(content, [])
    {:ok, embedding, "ops-center-test-embedding-1536"}
  end
end
