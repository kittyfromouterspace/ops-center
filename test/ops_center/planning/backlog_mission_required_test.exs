defmodule OpsCenter.Planning.BacklogMissionRequiredTest do
  @moduledoc """
  B-5431: a new ticket names at least one mission. A ticket with no mission is
  readable by every signed-in user and key, so the mission is what keeps a
  ticket to its members.

  Existing tickets with no mission (made here through the import action, which
  is unchanged) still load and are editable.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.AgentFindingFile
  alias OpsCenter.Domain.OptimizationMissionFile
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.Missions

  setup do
    admin = Factory.create!(:admin, %{email: "admin@example.org"})
    Factory.create!(:project, %{slug: "req-one"})
    Factory.create!(:project, %{slug: "req-two"})
    %{admin: admin}
  end

  defp platform_mission! do
    :project |> Factory.create!(%{slug: "ops_center"}) |> Ash.Seed.update!(%{system: true})
  end

  defp slugs(number) do
    {:ok, item} = BacklogItem.by_number(number, authorize?: false, load: [:projects])
    item.projects |> Enum.map(& &1.slug) |> Enum.sort()
  end

  defp message(error), do: OpsCenterWeb.ErrorMessage.message(error)

  defp old_ticket!(number) do
    {:ok, item} = BacklogItem.upsert(number, %{title: "From before the rule"}, authorize?: false)
    item
  end

  describe "create" do
    test "with no mission is refused, and the error names the field", %{admin: admin} do
      for attrs <- [%{}, %{project_slugs: []}, %{project_slugs: ["", "  "]}] do
        assert {:error, error} =
                 BacklogItem.create(Map.put(attrs, :title, "No mission"), actor: admin)

        assert Exception.message(error) =~ "project_slugs"
        assert message(error) =~ "mission"
      end

      assert {:error, _} = BacklogItem.create(%{title: "System write"}, authorize?: false)
    end

    test "with a slug that names no mission is refused, and the message lists it", %{admin: admin} do
      assert {:error, error} =
               BacklogItem.create(%{title: "Typo", project_slugs: ["req-oen"]}, actor: admin)

      assert Exception.message(error) =~ "req-oen"
    end

    test "with one mission, and with several, succeeds", %{admin: admin} do
      assert {:ok, one} =
               BacklogItem.create(%{title: "One", project_slugs: ["req-one"]}, actor: admin)

      assert slugs(one.number) == ["req-one"]

      assert {:ok, two} =
               BacklogItem.create(%{title: "Two", project_slugs: ["req-one", "req-two"]},
                 actor: admin
               )

      assert slugs(two.number) == ["req-one", "req-two"]
    end

    test "an unknown slug beside a known one is still ignored (B-298)", %{admin: admin} do
      assert {:ok, item} =
               BacklogItem.create(%{title: "Mixed", project_slugs: ["req-one", "not-a-mission"]},
                 actor: admin
               )

      assert slugs(item.number) == ["req-one"]
    end
  end

  describe "a ticket from before the rule" do
    test "loads and is editable without a mission", %{admin: admin} do
      old_ticket!("B-9100")

      assert {:ok, item} = BacklogItem.by_number("B-9100", actor: admin)
      assert {:ok, item} = BacklogItem.update(item, %{title: "Edited"}, actor: admin)
      assert item.title == "Edited"

      # The edit form always sends the missions field; empty stays allowed here.
      assert {:ok, _} =
               BacklogItem.update(item, %{title: "Again", project_slugs: []}, actor: admin)

      assert slugs("B-9100") == []

      assert {:ok, _} = BacklogItem.update(item, %{project_slugs: ["req-one"]}, actor: admin)
      assert slugs("B-9100") == ["req-one"]
    end
  end

  describe "update" do
    test "cannot take the last mission off a ticket", %{admin: admin} do
      {:ok, item} =
        BacklogItem.create(%{title: "Scoped", project_slugs: ["req-one"]}, actor: admin)

      for bad <- [[], ["not-a-mission"]] do
        assert {:error, error} = BacklogItem.update(item, %{project_slugs: bad}, actor: admin)
        assert Exception.message(error) =~ "project_slugs"
      end

      assert slugs(item.number) == ["req-one"]

      assert {:ok, _} = BacklogItem.update(item, %{project_slugs: ["req-two"]}, actor: admin)
      assert slugs(item.number) == ["req-two"]

      assert {:ok, _} = BacklogItem.update(item, %{title: "Title only"}, actor: admin)
      assert slugs(item.number) == ["req-two"]
    end
  end

  describe "callers inside the control plane" do
    @finding %{
      trigger_type: "alert",
      trigger_id: "alert-9100",
      title: "Replica lag on server2",
      summary: "Lag has grown for 40 minutes.",
      recommended_action: "Look at the replication stream."
    }

    @mission %{
      trigger_type: "cost",
      trigger_id: "req-one",
      title: "Shrink the idle footprint",
      objective: "Cut idle spend",
      dimension: "cost",
      metric: "monthly spend",
      baseline: "412",
      target: "300",
      expected_benefit: "110 saved",
      how_to_measure: "cost report",
      evidence: "CPU averaged 6%",
      confidence: "medium"
    }

    defp run(resource, args, actor) do
      resource |> Ash.ActionInput.for_action(:file, args) |> Ash.run_action(actor: actor)
    end

    test "the platform mission is the default", %{admin: admin} do
      assert Missions.platform() == []
      platform_mission!()
      assert Missions.platform() == ["ops_center"]

      assert {:ok, %{"number" => finding}} = run(AgentFindingFile, @finding, admin)
      assert slugs(finding) == ["ops_center"]

      assert {:ok, %{"number" => mission}} = run(OptimizationMissionFile, @mission, admin)
      assert slugs(mission) == ["ops_center"]
    end

    test "missions named by the caller win", %{admin: admin} do
      platform_mission!()

      assert {:ok, %{"number" => finding}} =
               run(
                 AgentFindingFile,
                 Map.put(@finding, :project_slugs, ["req-one", "req-two"]),
                 admin
               )

      assert slugs(finding) == ["req-one", "req-two"]

      assert {:ok, %{"number" => mission}} =
               run(OptimizationMissionFile, Map.put(@mission, :project_slugs, ["req-two"]), admin)

      assert slugs(mission) == ["req-two"]
    end

    test "with no platform mission and none named, the ticket is still filed, with no mission",
         %{admin: admin} do
      # A finding is never lost over this; the install is told in the log.
      assert {:ok, %{"number" => finding}} = run(AgentFindingFile, @finding, admin)
      assert slugs(finding) == []

      assert {:ok, %{"number" => mission}} = run(OptimizationMissionFile, @mission, admin)
      assert slugs(mission) == []

      # Naming only a slug that is no mission is the caller's error.
      assert {:error, error} =
               run(
                 AgentFindingFile,
                 Map.put(%{@finding | trigger_id: "x"}, :project_slugs, ["nope"]),
                 admin
               )

      assert Exception.message(error) =~ "nope"
    end
  end

  describe "create_backlog_item over MCP" do
    setup %{admin: admin} do
      {:ok, key} = ApiKey.create(admin.id, %{label: "test"}, actor: admin)
      %{key: key.__metadata__.plaintext_api_key}
    end

    defp call(conn, key, tool, args) do
      body =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => tool, "arguments" => args}
        })

      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer #{key}")
      |> post("/mcp", body)
    end

    defp error?(conn) do
      payload = Jason.decode!(conn.resp_body)
      get_in(payload, ["result", "isError"]) == true or Map.has_key?(payload, "error")
    end

    test "refuses a ticket with no mission and says which field", %{conn: conn, key: key} do
      answer = call(conn, key, "create_backlog_item", %{"input" => %{"title" => "No mission"}})

      assert error?(answer)
      assert answer.resp_body =~ "project_slugs"
      assert Ash.read!(BacklogItem, authorize?: false) == []
    end

    test "files a ticket for several missions", %{conn: conn, key: key} do
      answer =
        call(conn, key, "create_backlog_item", %{
          "input" => %{"title" => "Cross-cutting", "project_slugs" => ["req-one", "req-two"]}
        })

      refute error?(answer)
      [item] = Ash.read!(BacklogItem, authorize?: false)
      assert slugs(item.number) == ["req-one", "req-two"]
    end
  end

  describe "the form on the Backlog page" do
    test "refuses a ticket with no mission and says so", %{conn: conn, admin: admin} do
      {:ok, view, _} = conn |> log_in_user(admin) |> live(~p"/backlog")
      render_click(view, "toggle_new")

      assert view |> element("#new-ticket-form input[name='item[project_slugs]']") |> render() =~
               "required"

      render_hook(view, "create", %{"item" => %{"title" => "No mission", "project_slugs" => ""}})

      assert has_element?(view, "#new-ticket-error", "mission")
      assert Ash.read!(BacklogItem, authorize?: false) == []
    end

    test "files a ticket with a mission", %{conn: conn, admin: admin} do
      {:ok, view, _} = conn |> log_in_user(admin) |> live(~p"/backlog")
      render_click(view, "toggle_new")

      view
      |> form("#new-ticket-form", %{
        "item" => %{"title" => "With a mission", "project_slugs" => "req-one"}
      })
      |> render_submit()

      [item] = Ash.read!(BacklogItem, authorize?: false)
      assert slugs(item.number) == ["req-one"]
    end
  end
end
