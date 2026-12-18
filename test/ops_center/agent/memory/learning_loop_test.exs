defmodule OpsCenter.Agent.Memory.LearningLoopTest do
  use OpsCenter.DataCase, async: false

  import Ecto.Query

  alias OpsCenter.Agent.Memory
  alias OpsCenter.Agent.Memory.LearningLoop
  alias OpsCenter.Domain.LogFinding
  alias Recollect.Schema.Entry

  # The docs/incidents/ file tier was pruned from the publishing tree in
  # B-4729 (incident reviews are DB rows in v1). The file-ingestion path
  # still exists for orgs that keep incident files locally, so the suite
  # writes its own fixture write-up and removes it afterwards.
  @fixture_incident """
  # 2026-05-22 br_netfilter cascade (test fixture)

  ## What we learned

  Kernel module operations on running production systems are destructive:
  unloading br_netfilter at runtime broke traffic on the host.

  ## What changed

  Added a guard refusing br_netfilter unload outside maintenance windows.
  """

  setup do
    path = "docs/incidents/2026-05-22-br-netfilter-cascade.md"
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, @fixture_incident)

    on_exit(fn ->
      File.rm(path)
      File.rmdir("docs/incidents")
    end)

    :ok
  end

  describe "sync_incidents/1 path allow-list (sobelow Traversal.FileModule)" do
    test "refuses a repo file that is not an incident writeup" do
      # `incident_paths` is caller-supplied and `read_incident/1` falls through
      # to reading straight off disk, so without the allow-list any repo file
      # could be ingested into agent memory as though it were an incident.
      # DocumentSync guarded this; LearningLoop did not — exactly the drift
      # DocAllowlist's moduledoc warns about.
      for path <- ["config/prod.exs", "mix.exs", "docs/manifest.md"] do
        assert %{scanned: 0, learned: 0, skipped: 1, failed: 0} =
                 LearningLoop.sync_incidents(incident_paths: [path]),
               "#{path} must not be ingestible as an incident"
      end
    end

    test "refuses a path that tries to escape the repo root" do
      assert %{scanned: 0, learned: 0, skipped: 1, failed: 0} =
               LearningLoop.sync_incidents(incident_paths: ["../../../../etc/passwd"])
    end

    test "still accepts a genuine incident writeup" do
      # The guard must not break the actual job.
      assert %{scanned: 1, learned: learned, failed: 0} =
               LearningLoop.sync_incidents(incident_paths: ["docs/incidents/2026-05-22-br-netfilter-cascade.md"])

      assert learned > 0
    end
  end

  describe "sync_incidents/1" do
    test "imports incident learning sections as idempotent lightweight memories" do
      path = "docs/incidents/2026-05-22-br-netfilter-cascade.md"

      assert %{scanned: 1, learned: learned, failed: 0} =
               LearningLoop.sync_incidents(incident_paths: [path])

      assert learned > 0

      assert %{scanned: 1, learned: 0, unchanged: ^learned, failed: 0} =
               LearningLoop.sync_incidents(incident_paths: [path])

      entries =
        Repo.all(
          from(e in Entry,
            where: like(e.source_id, ^"incident:#{path}:%"),
            order_by: e.source_id
          )
        )

      assert length(entries) == learned
      assert Enum.any?(entries, &(&1.metadata["section"] == "what_we_learned"))
      assert Enum.any?(entries, &(&1.metadata["section"] == "what_changed"))
      assert Enum.all?(entries, &(&1.metadata["source_link"] == path))
      assert Enum.all?(entries, &("incident" in &1.metadata["tags"]))
    end

    test "search returns an imported incident lesson and source metadata is present" do
      path = "docs/incidents/2026-05-22-br-netfilter-cascade.md"

      assert %{learned: learned, failed: 0} = LearningLoop.sync_incidents(incident_paths: [path])
      assert learned > 0

      assert {:ok, _count} =
               Recollect.Maintenance.Reembed.run(
                 tables: ["recollect_entries"],
                 embedding_fn: &test_embedding/1
               )

      assert {:ok, context_pack} =
               Memory.search("why should operators not unload br_netfilter at runtime?",
                 tier: :lightweight,
                 min_score: -1.0,
                 limit: 5
               )

      formatted = Memory.format_context(context_pack)

      assert formatted =~ "Relevant Knowledge"
      assert formatted =~ "br_netfilter"
      assert formatted =~ "Kernel module operations on running production systems are destructive"

      entry =
        Repo.one!(
          from(e in Entry,
            where: like(e.source_id, ^"incident:#{path}:what_we_learned:%"),
            limit: 1
          )
        )

      assert entry.metadata["source_link"] == path
      assert entry.metadata["explicit_text"] == true
    end
  end

  describe "sync_resolved_log_findings/1" do
    test "imports resolved log findings as idempotent outcome memories" do
      finding =
        create_resolved_finding(%{
          rule_name: :cron_not_run,
          scope_key: "example_app",
          message: "Cron job sitemap_refresh failed three times",
          agent_context: "The cron job failed after deploy; inspect scheduler logs."
        })

      assert %{scanned: 1, learned: 1, failed: 0} = LearningLoop.sync_resolved_log_findings()

      assert %{scanned: 1, learned: 0, unchanged: 1, failed: 0} =
               LearningLoop.sync_resolved_log_findings()

      entry =
        Repo.one!(from(e in Entry, where: e.source_id == ^"log_finding:#{finding.id}:resolved"))

      assert entry.entry_type == "outcome"
      assert entry.metadata["source_type"] == "log_finding"
      assert entry.metadata["source_link"] == "/log-analysis?id=#{finding.id}"
      assert entry.metadata["inferred_from_resolution"] == true
      assert entry.content =~ "Cron job sitemap_refresh failed three times"
      assert entry.content =~ "Rule: cron_not_run"
    end
  end

  defp create_resolved_finding(attrs) do
    params =
      Map.merge(
        %{
          rule_name: :cron_not_run,
          scope_key: "test-project",
          severity: :warning,
          message: "Test finding",
          evidence: %{},
          stack_context: %{},
          agent_context: "Test diagnostic context",
          metadata: %{}
        },
        attrs
      )

    {:ok, finding} = LogFinding.create(params, authorize?: false)

    finding
    |> Ash.Changeset.for_update(:resolve, %{}, authorize?: false)
    |> Ash.update!()
  end

  defp test_embedding(content) do
    {:ok, embedding} = OpsCenter.Support.RecollectEmbeddingProvider.embed(content, [])
    {:ok, embedding, "ops-center-test-embedding-1536"}
  end
end
