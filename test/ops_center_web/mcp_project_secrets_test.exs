defmodule OpsCenterWeb.McpProjectSecretsTest do
  @moduledoc """
  B-2018: the Project MCP tools never return a credential.

  `list_projects` used to hand every release cookie, Discord webhook URL and a
  `webhook_secret` misfiled into config to any MCP reader — straight into agent
  transcripts. These go through the real `/mcp` endpoint, the path the leak
  took.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory

  @cookie "cookie_SHOULD_NEVER_LEAK_1234"
  @webhook "https://discord.com/api/webhooks/1/WEBHOOK_SHOULD_NEVER_LEAK"
  @config_secret "0fefa3226953208a96afCONFIGSECRET"

  defp mcp_call(conn, key, tool, args) do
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
    |> response(200)
  end

  setup do
    admin = Factory.create!(:admin, %{email: "secrets@example.org"})
    {:ok, key} = ApiKey.create(admin.id, %{label: "test"}, actor: admin)

    project =
      Factory.create!(:project, %{
        release_cookie: @cookie,
        discord_webhook_url: @webhook,
        config: %{"APP_RUN_USER" => "app", "webhook_secret" => @config_secret}
      })

    %{key: key.__metadata__.plaintext_api_key, project: project}
  end

  test "list_projects returns no credential and redacts secret-shaped config", %{
    conn: conn,
    key: key,
    project: project
  } do
    # Act
    body = mcp_call(conn, key, "list_projects", %{})

    # Assert
    assert body =~ project.slug
    refute body =~ @cookie
    refute body =~ "WEBHOOK_SHOULD_NEVER_LEAK"
    refute body =~ @config_secret
    assert body =~ "mcp_config"
    assert body =~ "APP_RUN_USER"
    assert body =~ "redacted"
  end

  test "get_project_by_slug returns no credential", %{conn: conn, key: key, project: project} do
    body = mcp_call(conn, key, "get_project_by_slug", %{"input" => %{"slug" => project.slug}})

    assert body =~ project.slug
    refute body =~ @cookie
    refute body =~ "WEBHOOK_SHOULD_NEVER_LEAK"
    refute body =~ @config_secret
  end

  test "every public Project attribute is either returned or deliberately withheld" do
    # Arrange
    public =
      Project |> Ash.Resource.Info.public_attributes() |> MapSet.new(& &1.name)

    returned = MapSet.new(OpsCenter.Domain.mcp_project_fields())

    # Act
    withheld = MapSet.difference(public, returned)

    # Assert: a new public attribute must be added to @mcp_project_fields or
    # consciously withheld here — never silently exposed or dropped.
    assert withheld == MapSet.new([:config, :release_cookie, :discord_webhook_url])
    assert MapSet.subset?(returned, public)
  end
end
