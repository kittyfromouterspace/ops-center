defmodule OpsCenterWeb.Plugs.VerifyGitHubWebhookRepoUrlTest do
  @moduledoc """
  B-24: a project whose repo is a git@ URL, and whose slug differs from the
  repo name, is found from the delivery's repository.full_name, so its own
  webhook secret verifies the signature.
  """
  use OpsCenter.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory
  alias OpsCenterWeb.Plugs.VerifyGitHubWebhook

  setup do
    original = Application.get_env(:ops_center, :github_webhook_secret)
    Application.put_env(:ops_center, :github_webhook_secret, nil)
    on_exit(fn -> Application.put_env(:ops_center, :github_webhook_secret, original) end)

    project = Factory.create!(:project, %{repo: "git@github.com:acme/web-app.git"})

    :ok =
      Secret.set_secret(project.slug, "github_webhook_secret", "per-project-secret", "t", authorize?: false)

    {:ok, project: project}
  end

  defp deliver(payload, secret) do
    sig =
      "sha256=" <> (:hmac |> :crypto.mac(:sha256, secret, payload) |> Base.encode16(case: :lower))

    :post
    |> conn("/api/webhooks/github", payload)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-hub-signature-256", sig)
    |> put_private(:raw_body, payload)
    |> VerifyGitHubWebhook.call([])
  end

  test "a delivery signed with the project's secret passes", %{project: project} do
    conn =
      deliver(
        ~s|{"ref":"refs/heads/main","repository":{"full_name":"Acme/web-app"}}|,
        "per-project-secret"
      )

    refute conn.halted
    assert conn.assigns.webhook_project.id == project.id
  end

  test "a wrong signature is still refused" do
    conn = deliver(~s|{"repository":{"full_name":"acme/web-app"}}|, "wrong")
    assert conn.halted
    assert conn.status == 401
  end
end
