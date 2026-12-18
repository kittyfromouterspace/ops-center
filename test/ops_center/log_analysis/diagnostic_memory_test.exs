defmodule OpsCenter.LogAnalysis.DiagnosticMemoryTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Memory
  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.LogAnalysis.DiagnosticFormat

  test "formatted findings include retrieved operational memory when available" do
    assert {:ok, _entry} =
             Memory.remember_once(
               "For cron_not_run on example_app, first check scheduler logs and recent deployments before changing infrastructure.",
               source_id: "test:finding:cron_not_run:example_app",
               entry_type: "outcome",
               source: "system",
               metadata: %{
                 "source_type" => "log_finding",
                 "source_link" => "/log-analysis?id=prior",
                 "tags" => ["outcome", "finding:cron_not_run", "project:example_app"]
               }
             )

    assert {:ok, _count} =
             Recollect.Maintenance.Reembed.run(
               tables: ["recollect_entries"],
               embedding_fn: &test_embedding/1
             )

    finding = %LogFinding{
      rule_name: :cron_not_run,
      severity: :warning,
      message: "Cron job sitemap_refresh failed",
      scope_key: "example_app",
      evidence: %{
        "entries" => [%{"service" => "example_app", "level" => "error", "_msg" => "cron failed"}]
      },
      stack_context: %{},
      metadata: %{"cron_name" => "sitemap_refresh", "error_message" => "cron failed"}
    }

    formatted = DiagnosticFormat.format(finding)

    assert formatted =~ "## Retrieved Operational Memory"
    assert formatted =~ "historical operational memory"
    assert formatted =~ "scheduler logs"

    {contract_offset, _} = :binary.match(formatted, "## OpsCenter Hard Contract")
    {problem_offset, _} = :binary.match(formatted, "## Problem")
    {memory_offset, _} = :binary.match(formatted, "## Retrieved Operational Memory")
    {cause_offset, _} = :binary.match(formatted, "## Likely Cause")

    assert contract_offset < problem_offset
    assert problem_offset < memory_offset
    assert memory_offset < cause_offset
  end

  defp test_embedding(content) do
    {:ok, embedding} = OpsCenter.Support.RecollectEmbeddingProvider.embed(content, [])
    {:ok, embedding, "ops-center-test-embedding-1536"}
  end
end
