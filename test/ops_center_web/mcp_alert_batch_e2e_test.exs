defmodule OpsCenterWeb.McpAlertBatchE2ETest do
  @moduledoc """
  B-2318 end to end through the real MCP server, with a NON-admin key and the
  exact argument shapes the coding-agent service's DepFixes sends: claim a
  {project, dependencies} batch, see it in `list_alert_claims` (with the
  `project_slug` the harness matches on), scope `active_alerts`, read the batch,
  release it.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertAffectedProject
  alias OpsCenter.Factory

  # B-4846: these keys act fleet-wide (the single-team model). The tenant
  # boundary itself is covered by OpsCenter.TenantIsolationTest.
  setup do
    prev = Application.get_env(:ops_center, :user_role_scope)
    Application.put_env(:ops_center, :user_role_scope, :fleet)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :user_role_scope, prev),
        else: Application.delete_env(:ops_center, :user_role_scope)
    end)

    :ok
  end

  defp key_for(user) do
    {:ok, key} = ApiKey.create(user.id, %{label: "batch-e2e"}, authorize?: false)
    key.__metadata__.plaintext_api_key
  end

  defp mcp(conn, key, tool, args) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => tool, "arguments" => args}
      })

    resp =
      conn
      |> recycle()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer #{key}")
      |> post("/mcp", body)

    payload = Jason.decode!(resp.resp_body)
    refute get_in(payload, ["result", "isError"]) == true, "#{tool} errored: #{inspect(payload)}"
    [%{"text" => text} | _] = get_in(payload, ["result", "content"])
    Jason.decode!(text)
  end

  test "claim → list (with project_slug) → scoped read → batch → release", %{conn: conn} do
    key = key_for(Factory.create!(:user, %{platform_role: :user}))
    project = Factory.create!(:project)

    for pkg <- ["phoenix", "ecto"] do
      alert =
        Alert.create!(
          %{
            service_name: "#{project.slug}/#{pkg}",
            alert_type: :dep_outdated,
            status: :active,
            project_id: project.id,
            category: :dependencies,
            metadata: %{"package_name" => pkg}
          },
          authorize?: false
        )

      Ash.create!(
        AlertAffectedProject,
        %{alert_id: alert.id, project_id: project.id, via: :owner},
        authorize?: false
      )
    end

    base = %{
      "project" => project.slug,
      "category" => "dependencies",
      "agent" => "coding_agent",
      "host" => "server5"
    }

    claim = mcp(conn, key, "claim_alert_batch", %{"input" => Map.put(base, "lease_hours", 24)})
    assert claim["forked"] == false
    assert length(claim["batch"]["alerts"]) == 2

    claims = mcp(conn, key, "list_alert_claims", %{"input" => %{"category" => "dependencies"}})
    assert [%{"claimant" => "coding_agent@server5", "project_slug" => slug}] = claims
    assert slug == project.slug

    scoped =
      mcp(conn, key, "active_alerts", %{
        "limit" => 50,
        "input" => %{
          "project" => project.slug,
          "category" => "dependencies",
          "owned_only" => true
        }
      })

    assert scoped |> Enum.map(& &1["service_name"]) |> Enum.sort() ==
             ["#{project.slug}/ecto", "#{project.slug}/phoenix"]

    assert Enum.all?(scoped, &(&1["category"] == "dependencies"))

    batch =
      mcp(conn, key, "alert_work_batch", %{
        "input" => %{"project" => project.slug, "category" => "dependencies"}
      })

    assert batch["claimed"] == true

    released = mcp(conn, key, "release_alert_batch", %{"input" => base})
    assert released["still_open"] == 2

    assert mcp(conn, key, "list_alert_claims", %{"input" => %{"category" => "dependencies"}}) ==
             []
  end
end
