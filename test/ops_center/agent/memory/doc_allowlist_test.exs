defmodule OpsCenter.Agent.Memory.DocAllowlistTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Agent.Memory.DocAllowlist

  describe "allowed?/1" do
    test "allows the curated knowledge surfaces" do
      assert DocAllowlist.allowed?("docs/manifest.md")
      assert DocAllowlist.allowed?("CLAUDE.md")
      assert DocAllowlist.allowed?("docs/architecture.md")
      assert DocAllowlist.allowed?("docs/operational-knowledge/deploy-and-reconciler.md")
      assert DocAllowlist.allowed?("docs/playbook/01-hard-rules.md")
      assert DocAllowlist.allowed?("infrastructure/runbooks/host-services.md")
      # Project *decision* docs stay allow-listed.
      assert DocAllowlist.allowed?("docs/projects/history/planning-store/feature-draft.md")
      # Runtime guard still accepts locally-kept incident files (not baked).
      assert DocAllowlist.allowed?("docs/incidents/2026-05-22-br-netfilter-cascade.md")
    end

    test "backlog ticket files are NOT allow-listed (B-294: they ingest live from the DB)" do
      refute DocAllowlist.allowed?("docs/backlog/B-244-runtime-insight-ingestion.md")
      refute DocAllowlist.allowed?("docs/backlog/history/B-001-remove-db-health-check.md")
    end

    test "rejects non-markdown and out-of-scope paths" do
      refute DocAllowlist.allowed?("mix.exs")
      refute DocAllowlist.allowed?("docs/architecture.txt")
      refute DocAllowlist.allowed?("lib/ops_center/agent/memory.ex")
      refute DocAllowlist.allowed?("config/runtime.exs")
      refute DocAllowlist.allowed?("README.md")
    end
  end

  describe "category/1" do
    test "labels by surface" do
      assert DocAllowlist.category("docs/manifest.md") == "manifest"
      assert DocAllowlist.category("CLAUDE.md") == "project-guide"
      assert DocAllowlist.category("docs/architecture.md") == "design"

      assert DocAllowlist.category("docs/operational-knowledge/diagnosis-recipes.md") ==
               "operational-knowledge"

      assert DocAllowlist.category("docs/playbook/02-security.md") == "playbook"
      assert DocAllowlist.category("infrastructure/runbooks/host-services.md") == "runbook"

      assert DocAllowlist.category("docs/projects/history/planning-store/x.md") ==
               "decision"

      assert DocAllowlist.category("docs/projects/x/y.md") == "decision"
      assert DocAllowlist.category("docs/incidents/x.md") == "incident"
    end
  end
end
