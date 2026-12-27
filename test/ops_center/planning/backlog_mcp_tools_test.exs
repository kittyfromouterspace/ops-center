defmodule OpsCenter.Planning.BacklogMcpToolsTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Policy
  alias OpsCenter.Planning.BacklogItem

  @admin %{platform_role: :admin}

  describe "search/1 (the search_backlog tool action)" do
    setup do
      OpsCenter.Factory.create!(:project, %{slug: "ops_center"})
      OpsCenter.Factory.create!(:project, %{slug: "example_app"})

      {:ok, _} =
        OpsCenter.Factory.create_ticket(
          %{
            number: "B-700",
            title: "Reconciler convergence",
            body: "shadow mode",
            status: :open,
            project_slugs: ["ops_center"]
          },
          authorize?: false
        )

      {:ok, _} =
        OpsCenter.Factory.create_ticket(
          %{
            number: "B-701",
            title: "Meili sharded serving",
            body: "federated read",
            status: :shipped,
            project_slugs: ["example_app"]
          },
          authorize?: false
        )

      :ok
    end

    test "free-text query is case-insensitive and matches title or body" do
      {:ok, hits} = BacklogItem.search(%{query: "meili"}, authorize?: false)
      assert Enum.map(hits, & &1.number) == ["B-701"]

      {:ok, hits} = BacklogItem.search(%{query: "SHADOW"}, authorize?: false)
      assert Enum.map(hits, & &1.number) == ["B-700"]
    end

    test "status + project facets filter" do
      {:ok, hits} = BacklogItem.search(%{status: :open}, authorize?: false)
      assert "B-700" in Enum.map(hits, & &1.number)
      refute "B-701" in Enum.map(hits, & &1.number)

      {:ok, hits} = BacklogItem.search(%{project: "example_app"}, authorize?: false)
      assert Enum.map(hits, & &1.number) == ["B-701"]
    end

    test "no arguments returns everything" do
      {:ok, hits} = BacklogItem.search(%{}, authorize?: false)
      numbers = Enum.map(hits, & &1.number)
      assert "B-700" in numbers and "B-701" in numbers
    end
  end

  describe "MCP exposure (B-289)" do
    test "planning read tools are in the read-only allow-list and classify as observe" do
      for tool <- [
            :list_backlog,
            :backlog_history,
            :get_backlog_item,
            :search_backlog,
            :list_incidents,
            :unreviewed_incidents
          ] do
        assert tool in Policy.read_only_mcp_tools()
        assert Policy.classify_mcp_tool(tool) == :observe
        assert Policy.mcp_tool_allowed?(tool)
      end
    end

    test "no planning write verb leaks into the read-only surface" do
      refute :create_backlog_item in Policy.read_only_mcp_tools()
      refute :ship_backlog_item in Policy.read_only_mcp_tools()
    end
  end

  describe "read policy" do
    test "a user-role actor may run the search action" do
      {:ok, _} = OpsCenter.Factory.create_ticket(%{number: "B-702", title: "x"}, actor: @admin)
      assert {:ok, _} = BacklogItem.search(%{query: "x"}, actor: %{platform_role: :user})
    end
  end
end
