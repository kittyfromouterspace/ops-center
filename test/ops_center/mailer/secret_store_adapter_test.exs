defmodule OpsCenter.Mailer.SecretStoreAdapterTest do
  @moduledoc """
  Mail with credentials from the secret store: read per mail, off without a
  key, loud when half configured. Not async: swaps the global Swoosh client.
  """
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureLog
  # DataCase imports Ecto.Query.from/2.
  import Swoosh.Email, except: [from: 2]

  alias OpsCenter.Accounts.User.Senders.AuthEmail
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Mailer.SecretStoreAdapter

  @stub __MODULE__

  setup do
    previous_client = Application.get_env(:swoosh, :api_client)
    previous_from = Application.fetch_env(:ops_center, :mailer_from)
    Application.put_env(:swoosh, :api_client, Swoosh.ApiClient.Req)
    Application.delete_env(:ops_center, :mailer_from)

    on_exit(fn ->
      Application.put_env(:swoosh, :api_client, previous_client)

      case previous_from do
        {:ok, from} -> Application.put_env(:ops_center, :mailer_from, from)
        :error -> Application.delete_env(:ops_center, :mailer_from)
      end
    end)

    test_pid = self()

    Req.Test.stub(@stub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:brevo, Map.new(conn.req_headers)["api-key"], Jason.decode!(body)})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(201, ~s({"messageId":"<m@brevo>"}))
    end)

    :ok
  end

  defp put_secret(key, value), do: :ok = Secret.set_secret("smtp", key, value, nil, authorize?: false)

  defp stubbed(email), do: put_private(email, :client_options, plug: {Req.Test, @stub})

  defp alert do
    new()
    |> Swoosh.Email.from({"OpsCenter Alerts", "ops@example.org"})
    |> to("person@example.com")
    |> subject("Alert")
    |> text_body("Hello")
    |> stubbed()
  end

  test "sends with the stored key and sender, keeping the display name" do
    put_secret("BREVO_API_KEY", "stored-key\n")
    put_secret("MAIL_FROM_ADDRESS", "it@example.com")

    assert {:ok, %{id: "<m@brevo>"}} = SecretStoreAdapter.deliver(alert(), [])
    assert_receive {:brevo, "stored-key", payload}
    assert payload["sender"] == %{"name" => "OpsCenter Alerts", "email" => "it@example.com"}
  end

  test "a rotated key applies to the next mail" do
    put_secret("BREVO_API_KEY", "old-key")
    put_secret("MAIL_FROM_ADDRESS", "it@example.com")
    assert {:ok, _} = SecretStoreAdapter.deliver(alert(), [])
    assert_receive {:brevo, "old-key", _}

    put_secret("BREVO_API_KEY", "new-key")
    assert {:ok, _} = SecretStoreAdapter.deliver(alert(), [])
    assert_receive {:brevo, "new-key", _}
  end

  test "without a key mail is off" do
    log =
      capture_log(fn ->
        assert {:ok, %{id: "mail-disabled"}} = SecretStoreAdapter.deliver(alert(), [])
      end)

    assert log =~ "mail disabled"
    refute_receive {:brevo, _, _}, 10
  end

  test "a key without a sender is an error that names no value" do
    put_secret("BREVO_API_KEY", "stored-key")

    log =
      capture_log(fn ->
        assert {:error, {:secret_missing, "MAIL_FROM_ADDRESS"}} =
                 SecretStoreAdapter.deliver(alert(), [])
      end)

    assert log =~ "MAIL_FROM_ADDRESS"
    refute log =~ "stored-key"
    refute log =~ "person@example.com"
  end

  test "sign-in mails carry a subject and the link in both bodies" do
    put_secret("BREVO_API_KEY", "stored-key")
    put_secret("MAIL_FROM_ADDRESS", "it@example.com")
    url = "https://ops.example.org/password-reset/abc"

    for template <- ~w(password-reset magic-link email-confirmation) do
      email = "person@example.com" |> AuthEmail.build(template, %{action_url: url}) |> stubbed()
      assert {:ok, _} = SecretStoreAdapter.deliver(email, [])
      assert_receive {:brevo, _, payload}
      assert payload["subject"] =~ "OpsCenter"
      assert payload["textContent"] =~ url
      assert payload["htmlContent"] =~ url
    end
  end

  # B-5407: Postmark used to render these from templates stored in the
  # Postmark account. Every provider now gets the repository's template.
  test "Postmark gets subject and body too, not a stored template" do
    previous = Application.get_env(:ops_center, OpsCenter.Mailer)
    Application.put_env(:ops_center, OpsCenter.Mailer, adapter: Swoosh.Adapters.Postmark)
    on_exit(fn -> Application.put_env(:ops_center, OpsCenter.Mailer, previous) end)

    email =
      AuthEmail.build("person@example.com", "magic-link", %{action_url: "https://x.example/1"})

    assert email.provider_options == %{}
    assert email.subject =~ "OpsCenter"
    assert email.html_body =~ "https://x.example/1"
  end
end
