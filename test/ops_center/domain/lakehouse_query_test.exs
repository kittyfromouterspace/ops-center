defmodule OpsCenter.Domain.LakehouseQueryTest do
  @moduledoc """
  B-5133 slice 2: the ops-center proxy surface for `lakehouse_query`.

  Authorization mirrors `run_project_query` (DbQueryAccess: tagged
  callers confined to their mission group, else admin-or-member), the
  broker refuses every project but mark_mesh before any credential or
  network touch, and the happy path is exercised against a stubbed
  upstream MCP endpoint (Req.Test) — no live mark_mesh needed.
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Accounts.User
  alias OpsCenter.Agent.Policy
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.LakehouseQuery, as: Broker
  alias OpsCenter.Repo

  setup do
    admin = Factory.create!(:admin)

    project =
      Factory.create!(:project, %{
        slug: "mark_mesh",
        agent_query_enabled: true,
        domains: ["api.markmesh.com"]
      })

    {:ok, admin: admin, project: project}
  end

  defp tag!(user, group), do: User.set_db_query_group!(user, group, authorize?: false)

  defp join(user, project) do
    ProjectMembership.add_member!(
      %{project_id: project.id, user_id: user.id, role: :member},
      authorize?: false
    )
  end

  defp run(params, actor) do
    OpsCenter.Domain.LakehouseQuery
    |> Ash.ActionInput.for_action(:lakehouse_query, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp error(params, actor) do
    assert {:ok, %{"error" => msg}} = run(params, actor)
    msg
  end

  defp store_credential!(admin) do
    Secret.set_secret("lakehouse_query", "mark_mesh", "test-service-token", "test", actor: admin)
  end

  @sql "SELECT count(*) AS n FROM {silver}"

  describe "authorization (DbQueryAccess, same gate as run_project_query)" do
    test "untagged admin reaches the broker (missing credential proves auth passed)", %{
      admin: admin
    } do
      msg = error(%{project: "mark_mesh", jurisdiction: "es", sql: @sql}, admin)
      assert msg =~ "credential"
    end

    test "a member (non-admin) reaches the broker", %{project: project} do
      member = Factory.create!(:user)
      join(member, project)

      msg = error(%{project: "mark_mesh", jurisdiction: "es", sql: @sql}, member)
      assert msg =~ "credential"
    end

    test "a caller tagged for another mission group is refused even when admin", %{
      admin: admin
    } do
      tagged = tag!(admin, "other_group")

      assert {:error, %Forbidden{}} =
               run(%{project: "mark_mesh", jurisdiction: "es", sql: @sql}, tagged)
    end

    test "a non-member non-admin is refused" do
      stranger = Factory.create!(:user)

      assert {:error, %Forbidden{}} =
               run(%{project: "mark_mesh", jurisdiction: "es", sql: @sql}, stranger)
    end
  end

  describe "broker guards" do
    test "unsupported projects are refused before any credential or HTTP touch", %{
      admin: admin
    } do
      blog =
        Factory.create!(:project, %{
          slug: "blog",
          agent_query_enabled: true,
          domains: ["api.example.com"]
        })

      join(admin, blog)

      assert {:error, :unsupported_project} =
               Broker.run("blog", "es", @sql, plug: {Req.Test, :lq_never})

      msg = error(%{project: "blog", jurisdiction: "es", sql: @sql}, admin)
      assert msg =~ "only for mark_mesh"
    end

    test "a supported project with agent queries disabled is refused", %{project: project} do
      project
      |> Ecto.Changeset.change(agent_query_enabled: false)
      |> Repo.update!()

      assert {:error, :not_enabled} = Broker.run("mark_mesh", "es", @sql, [])
    end

    test "no stored credential refuses cleanly", %{project: _project} do
      assert {:error, :no_lakehouse_query_credential} = Broker.run("mark_mesh", "es", @sql, [])
    end
  end

  describe "broker happy path (stubbed upstream MCP)" do
    test "posts tools/call with the service credential and returns the payload", %{
      admin: admin
    } do
      store_credential!(admin)

      Req.Test.stub(:lq_ok, fn conn ->
        assert [auth] = Plug.Conn.get_req_header(conn, "authorization")
        assert auth == "Bearer test-service-token"

        {:ok, raw, _} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        assert body["method"] == "tools/call"
        assert body["params"]["name"] == "lakehouse_query"
        assert body["params"]["arguments"]["jurisdiction"] == "es"
        assert body["params"]["arguments"]["sql"] =~ "{silver}"

        payload = %{
          "jurisdiction" => "es",
          "rows" => [%{"n" => 3}],
          "row_count" => 1,
          "truncated" => false,
          "executed_on" => "mark-mesh-compute-x",
          "duration_ms" => 42
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "result" => %{"structuredContent" => payload, "isError" => false, "content" => []}
          })
        )
      end)

      assert {:ok, payload} = Broker.run("mark_mesh", "es", @sql, plug: {Req.Test, :lq_ok})
      assert payload["rows"] == [%{"n" => 3}]
      assert payload["executed_on"] == "mark-mesh-compute-x"
    end

    test "upstream HTTP errors map without leaking the credential", %{admin: admin} do
      store_credential!(admin)

      Req.Test.stub(:lq_500, fn conn -> Plug.Conn.send_resp(conn, 500, "boom") end)

      assert {:error, {:upstream_http, 500}} =
               Broker.run("mark_mesh", "es", @sql, plug: {Req.Test, :lq_500})
    end

    test "an upstream tool error surfaces as upstream_error, token-free", %{admin: admin} do
      store_credential!(admin)

      Req.Test.stub(:lq_err, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "result" => %{
              "isError" => true,
              "content" => [%{"type" => "text", "text" => "refused: bad sql"}]
            }
          })
        )
      end)

      assert {:error, {:upstream_error, message}} =
               Broker.run("mark_mesh", "es", @sql, plug: {Req.Test, :lq_err})

      assert message =~ "refused"
      refute message =~ "test-service-token"
    end
  end

  describe "exposure classification" do
    test "lakehouse_query is its own revocable class, exposed but never read-only-observe" do
      assert Policy.classify_mcp_tool(:lakehouse_query) == :lakehouse_query
      assert :lakehouse_query in Policy.mcp_exposed_tools()
      assert :lakehouse_query in Policy.lakehouse_query_mcp_tools()
      refute Policy.mcp_tool_allowed?(:lakehouse_query)
    end
  end
end
