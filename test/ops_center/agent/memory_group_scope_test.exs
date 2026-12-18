defmodule OpsCenter.Agent.MemoryGroupScopeTest do
  @moduledoc "B-309: three-tier memory scope — project → group → shared."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Memory
  alias OpsCenter.Factory

  describe "resolve_scope/1 + resolve_read_scopes/1" do
    test "group: address is a single write scope, derived and stable" do
      assert {:ok, scope_a} = Memory.resolve_scope("group:example_app")
      assert {:ok, scope_b} = Memory.resolve_scope("group:example_app")
      assert scope_a == scope_b
      assert {:ok, other} = Memory.resolve_scope("group:ops_center")
      refute scope_a == other
    end

    test "project read scopes = [project, group?, shared]" do
      group = "fam-#{System.unique_integer([:positive])}"

      project =
        Factory.create!(:project, %{
          slug: "p-#{System.unique_integer([:positive])}",
          mission_group: group
        })

      {:ok, scopes} = Memory.resolve_read_scopes(project.slug)
      {:ok, [group_scope]} = {:ok, [elem(Memory.resolve_scope("group:#{group}"), 1)]}

      assert hd(scopes) == project.id
      assert group_scope in scopes
      assert List.last(scopes) == elem(Memory.resolve_scope("shared"), 1)
    end

    test "ungrouped project read scopes = [project, ops, shared] (no group tier)" do
      project = Factory.create!(:project, %{slug: "p-#{System.unique_integer([:positive])}"})
      {:ok, scopes} = Memory.resolve_read_scopes(project.slug)

      assert scopes == [
               project.id,
               elem(Memory.resolve_scope("ops"), 1),
               elem(Memory.resolve_scope("shared"), 1)
             ]
    end

    test "group: read scopes include every member project + shared" do
      group = "fam-#{System.unique_integer([:positive])}"

      m1 =
        Factory.create!(:project, %{
          slug: "m1-#{System.unique_integer([:positive])}",
          mission_group: group
        })

      m2 =
        Factory.create!(:project, %{
          slug: "m2-#{System.unique_integer([:positive])}",
          mission_group: group
        })

      {:ok, scopes} = Memory.resolve_read_scopes("group:#{group}")
      assert m1.id in scopes
      assert m2.id in scopes
      assert elem(Memory.resolve_scope("group:#{group}"), 1) in scopes
      assert elem(Memory.resolve_scope("shared"), 1) in scopes
    end
  end

  describe "writes + three-tier search" do
    test "a project search sees project + group + shared; a group write reaches members" do
      group = "fam-#{System.unique_integer([:positive])}"

      p1 =
        Factory.create!(:project, %{
          slug: "p1-#{System.unique_integer([:positive])}",
          mission_group: group
        })

      p2 =
        Factory.create!(:project, %{
          slug: "p2-#{System.unique_integer([:positive])}",
          mission_group: group
        })

      with_embedding_disabled(fn ->
        {:ok, _} = Memory.remember_for_project("widget p1 detail about the gronk cache", p1.slug)

        {:ok, entry} =
          Memory.remember_for_project(
            "family rule: gronk cache is shared across the family",
            "group:#{group}"
          )

        assert entry.metadata["group"] == group
        {:ok, _} = Memory.remember_for_project("team rule: gronk cache global note", "shared")
      end)

      reembed!()

      # p1 sees its own + group + shared
      assert {:ok, p1_pack} =
               Memory.search_for_project("gronk cache", p1.slug,
                 tier: :lightweight,
                 min_score: -1.0,
                 limit: 20
               )

      p1_text = Memory.format_context(p1_pack)
      assert p1_text =~ "p1 detail"
      assert p1_text =~ "shared across the family"
      assert p1_text =~ "global note"

      # p2 (a sibling that wrote nothing) still sees the GROUP memory + shared, not p1's project note
      assert {:ok, p2_pack} =
               Memory.search_for_project("gronk cache", p2.slug,
                 tier: :lightweight,
                 min_score: -1.0,
                 limit: 20
               )

      p2_text = Memory.format_context(p2_pack)
      assert p2_text =~ "shared across the family"
      refute p2_text =~ "p1 detail"

      # group search spans members
      assert {:ok, g_pack} =
               Memory.search_for_project("gronk cache", "group:#{group}",
                 tier: :lightweight,
                 min_score: -1.0,
                 limit: 20
               )

      g_text = Memory.format_context(g_pack)
      assert g_text =~ "shared across the family"
      assert g_text =~ "p1 detail"
    end

    test "a group write with zero members succeeds (no validation)" do
      with_embedding_disabled(fn ->
        assert {:ok, _entry} =
                 Memory.remember_for_project(
                   "lesson for an empty family",
                   "group:newfam-#{System.unique_integer([:positive])}"
                 )
      end)
    end
  end

  describe "operational-knowledge tier (ops)" do
    test "\"ops\" is a single write target and every project read includes ops + shared" do
      assert {:ok, ops} = Memory.resolve_scope("ops")
      assert ops == OpsCenter.Agent.ContextBuilder.agent_scope_id()

      project = Factory.create!(:project, %{slug: "p-#{System.unique_integer([:positive])}"})
      {:ok, scopes} = Memory.resolve_read_scopes(project.slug)
      assert ops in scopes
      assert elem(Memory.resolve_scope("shared"), 1) in scopes
    end

    test "an ops lesson reaches every project; another project's memory never crosses over" do
      mm = Factory.create!(:project, %{slug: "mm-#{System.unique_integer([:positive])}"})
      lf = Factory.create!(:project, %{slug: "lf-#{System.unique_integer([:positive])}"})

      with_embedding_disabled(fn ->
        {:ok, _} =
          Memory.remember_for_project(
            "recovery recipe: restart patroni then reinit the gronk",
            "ops"
          )

        {:ok, _} =
          Memory.remember_for_project("other_app quirk: the gronk splat domain", lf.slug)
      end)

      reembed!()

      # ops knowledge surfaces in example_app
      assert {:ok, ops_pack} =
               Memory.search_for_project("gronk", mm.slug,
                 tier: :lightweight,
                 min_score: -1.0,
                 limit: 20
               )

      assert Memory.format_context(ops_pack) =~ "recovery recipe"

      # the other project's memory does NOT cross into example_app (logical boundary)
      refute Memory.format_context(ops_pack) =~ "splat domain"
    end
  end

  defp with_embedding_disabled(fun) do
    prev = Application.get_env(:recollect, :embedding)
    Application.put_env(:recollect, :embedding, provider: nil)

    try do
      fun.()
    after
      Application.put_env(:recollect, :embedding, prev)
    end
  end

  defp reembed! do
    {:ok, _} =
      Recollect.Maintenance.Reembed.run(
        tables: ["recollect_entries"],
        embedding_fn: fn content ->
          {:ok, embedding} = OpsCenter.Support.RecollectEmbeddingProvider.embed(content, [])
          {:ok, embedding, "ops-center-test-embedding-1536"}
        end
      )
  end
end
