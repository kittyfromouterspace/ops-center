defmodule OpsCenterWeb.Plugs.VerifyGitHubWebhookTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias OpsCenterWeb.Plugs.VerifyGitHubWebhook

  @secret "test-webhook-secret"

  defp sign_payload(payload, secret) do
    "sha256=" <> (:hmac |> :crypto.mac(:sha256, secret, payload) |> Base.encode16(case: :lower))
  end

  defp build_webhook_conn(payload, signature) do
    :post
    |> conn("/api/webhooks/github", payload)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-hub-signature-256", signature)
    |> put_private(:raw_body, payload)
  end

  describe "call/2 with valid configuration" do
    setup do
      # Ensure the webhook secret is configured for tests
      original = Application.get_env(:ops_center, :github_webhook_secret)
      Application.put_env(:ops_center, :github_webhook_secret, @secret)
      on_exit(fn -> Application.put_env(:ops_center, :github_webhook_secret, original) end)
      :ok
    end

    test "passes through with valid HMAC signature" do
      payload = ~s|{"action":"push","ref":"refs/heads/main"}|
      signature = sign_payload(payload, @secret)

      conn =
        payload
        |> build_webhook_conn(signature)
        |> VerifyGitHubWebhook.call([])

      refute conn.halted
    end

    test "rejects request with invalid signature" do
      payload = ~s|{"action":"push"}|
      signature = sign_payload(payload, "wrong-secret")

      conn =
        payload
        |> build_webhook_conn(signature)
        |> VerifyGitHubWebhook.call([])

      assert conn.halted
      assert conn.status == 401
      assert Jason.decode!(conn.resp_body) == %{"error" => "Invalid signature"}
    end

    test "rejects request with missing signature header" do
      payload = ~s|{"action":"push"}|

      conn =
        :post
        |> conn("/api/webhooks/github", payload)
        |> put_req_header("content-type", "application/json")
        |> put_private(:raw_body, payload)
        |> VerifyGitHubWebhook.call([])

      assert conn.halted
      assert conn.status == 401
      assert Jason.decode!(conn.resp_body) == %{"error" => "Missing signature"}
    end

    test "rejects request with tampered payload" do
      original_payload = ~s|{"action":"push","ref":"refs/heads/main"}|
      signature = sign_payload(original_payload, @secret)

      tampered_payload = ~s|{"action":"push","ref":"refs/heads/evil"}|

      conn =
        tampered_payload
        |> build_webhook_conn(signature)
        |> VerifyGitHubWebhook.call([])

      assert conn.halted
      assert conn.status == 401
    end
  end

  describe "call/2 without configuration" do
    setup do
      original = Application.get_env(:ops_center, :github_webhook_secret)
      Application.put_env(:ops_center, :github_webhook_secret, nil)
      on_exit(fn -> Application.put_env(:ops_center, :github_webhook_secret, original) end)
      :ok
    end

    test "returns 401 when no matching secret found (global nil, no project)" do
      payload = ~s|{"action":"push"}|
      signature = sign_payload(payload, "any-secret")

      conn =
        payload
        |> build_webhook_conn(signature)
        |> VerifyGitHubWebhook.call([])

      assert conn.halted
      assert conn.status == 401
    end

    test "returns 401 when global secret is empty and no project match" do
      Application.put_env(:ops_center, :github_webhook_secret, "")

      payload = ~s|{"action":"push"}|
      signature = sign_payload(payload, "any-secret")

      conn =
        payload
        |> build_webhook_conn(signature)
        |> VerifyGitHubWebhook.call([])

      assert conn.halted
      assert conn.status == 401
    end
  end

  describe "init/1" do
    test "passes through options unchanged" do
      assert VerifyGitHubWebhook.init(foo: :bar) == [foo: :bar]
    end
  end

  describe "B-3077 rotation: comma-separated global secrets" do
    setup do
      original = Application.get_env(:ops_center, :github_webhook_secret)
      Application.put_env(:ops_center, :github_webhook_secret, "new-secret, old-secret")
      on_exit(fn -> Application.put_env(:ops_center, :github_webhook_secret, original) end)
      :ok
    end

    test "a hook signed with either the new or the old secret is accepted" do
      payload = ~s|{"action":"push"}|

      for secret <- ["new-secret", "old-secret"] do
        conn =
          payload
          |> build_webhook_conn(sign_payload(payload, secret))
          |> VerifyGitHubWebhook.call([])

        refute conn.halted, "signed with #{secret}"
      end
    end

    test "a hook signed with neither is still rejected" do
      payload = ~s|{"action":"push"}|

      conn =
        payload
        |> build_webhook_conn(sign_payload(payload, "other"))
        |> VerifyGitHubWebhook.call([])

      assert conn.halted
      assert conn.status == 401
    end

    test "global_secrets/1 splits, trims and drops blanks" do
      assert VerifyGitHubWebhook.global_secrets("a, b,,") == ["a", "b"]
      assert VerifyGitHubWebhook.global_secrets("single") == ["single"]
      assert VerifyGitHubWebhook.global_secrets(nil) == []
    end
  end
end
