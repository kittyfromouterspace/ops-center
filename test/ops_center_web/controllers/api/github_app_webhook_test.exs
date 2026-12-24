defmodule OpsCenterWeb.Api.GitHubAppWebhookTest do
  @moduledoc """
  B-5295: the GitHub App delivers pushes for every repository it is installed
  on, signed with the app's webhook secret, to the same endpoint the per-repo
  hooks use.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.GitHubToken

  @moduletag :capture_log

  @app_secret "app-webhook-secret"

  setup do
    prev_gh = Application.fetch_env(:ops_center, :github_webhook_secret)
    prev_report = Application.fetch_env(:ops_center, :github_token_report)
    Application.put_env(:ops_center, :github_webhook_secret, "global-secret")
    test_pid = self()
    Application.put_env(:ops_center, :github_token_report, &send(test_pid, {:findings, &1}))
    GitHubToken.reset_cache()

    on_exit(fn ->
      restore(:github_webhook_secret, prev_gh)
      restore(:github_token_report, prev_report)
      GitHubToken.reset_cache()
    end)

    :ok =
      Secret.set_secret("github", "app_webhook_secret", @app_secret, "test", authorize?: false)

    project =
      Factory.create!(:project, %{
        slug: "apphook-#{System.unique_integer([:positive])}",
        repo: "git@github.com:acme/apphook-#{System.unique_integer([:positive])}.git",
        branch: "main"
      })

    %{project: project}
  end

  defp restore(k, {:ok, v}), do: Application.put_env(:ops_center, k, v)
  defp restore(k, :error), do: Application.delete_env(:ops_center, k)

  defp sign(body, secret), do: "sha256=" <> (:hmac |> :crypto.mac(:sha256, secret, body) |> Base.encode16(case: :lower))

  defp deliver(conn, event, payload, secret \\ @app_secret) do
    body = Jason.encode!(payload)

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-hub-signature-256", sign(body, secret))
    |> put_req_header("x-github-event", event)
    |> post("/api/webhooks/github", body)
  end

  defp full_name(project), do: project.repo |> String.replace("git@github.com:", "") |> String.replace_suffix(".git", "")

  test "an app-signed push for a known repository records the intent", %{
    conn: conn,
    project: project
  } do
    sha = "abcdef1234567890abcdef1234567890abcdef12"

    conn =
      deliver(conn, "push", %{
        "ref" => "refs/heads/main",
        "after" => sha,
        "repository" => %{"full_name" => full_name(project)},
        "pusher" => %{"name" => "dev"}
      })

    assert json_response(conn, 200)["status"] == "intent_recorded"
    assert {:ok, intent} = ProjectIntent.for_project(project.id, authorize?: false)
    assert intent.desired_source_ref == sha
  end

  test "an app-signed push for an unknown repository is ignored", %{conn: conn} do
    conn =
      deliver(conn, "push", %{
        "ref" => "refs/heads/main",
        "after" => "a",
        "repository" => %{"full_name" => "acme/nope"}
      })

    assert json_response(conn, 200)["status"] == "ignored"
  end

  test "a wrong signature is still refused", %{conn: conn} do
    conn = deliver(conn, "push", %{"repository" => %{"full_name" => "x/y"}}, "wrong")
    assert conn.status == 401
  end

  describe "installation events" do
    setup do
      :ok = Secret.set_secret("github", "app_installation_id", "777", "test", authorize?: false)
      :ok
    end

    test "this app's installation deleted: forgotten, and the alert raised", %{conn: conn} do
      conn =
        deliver(conn, "installation", %{"action" => "deleted", "installation" => %{"id" => 777}})

      assert json_response(conn, 200)["status"] == "installation_removed"

      assert {:ok, nil} =
               Secret.get_by_service_and_key("github", "app_installation_id",
                 authorize?: false,
                 not_found_error?: false
               )

      assert_received {:findings, [%{metadata: %{"source" => "installation"}}]}
    end

    test "another installation, or another action, changes nothing", %{conn: conn} do
      c1 =
        deliver(conn, "installation", %{"action" => "deleted", "installation" => %{"id" => 999}})

      c2 =
        deliver(conn, "installation_repositories", %{
          "action" => "added",
          "installation" => %{"id" => 777}
        })

      assert json_response(c1, 200)["status"] == "ignored"
      assert json_response(c2, 200)["status"] == "acknowledged"

      assert {:ok, %{}} =
               Secret.get_by_service_and_key("github", "app_installation_id",
                 authorize?: false,
                 not_found_error?: false
               )

      refute_received {:findings, _}
    end
  end
end
