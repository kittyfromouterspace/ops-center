defmodule OpsCenter.Mailer.BrevoDeliveryTest do
  @moduledoc """
  End to end through the Swoosh Brevo adapter and the Req API client used in
  production, with the HTTP call answered by a Req.Test stub: the mailer
  config from `Provider.from_env/1` produces a real Brevo API request.
  Not async: it swaps the global Swoosh API client.
  """
  use ExUnit.Case, async: false

  import Swoosh.Email

  alias OpsCenter.Mailer.Provider

  @stub __MODULE__

  setup do
    previous = Application.get_env(:swoosh, :api_client)
    Application.put_env(:swoosh, :api_client, Swoosh.ApiClient.Req)
    on_exit(fn -> Application.put_env(:swoosh, :api_client, previous) end)
    :ok
  end

  test "sends a transactional email through the Brevo API" do
    test_pid = self()

    Req.Test.stub(@stub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:brevo_request, conn.method, conn.request_path, conn.req_headers, body})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(201, ~s({"messageId":"<test-message@brevo>"}))
    end)

    %{mailer: config, from: from} =
      Provider.from_env(%{
        "BREVO_API_KEY" => "brevo-test-key",
        "MAIL_FROM_ADDRESS" => "ops@example.org",
        "MAIL_FROM_NAME" => "Example Ops"
      })

    email =
      new()
      |> from(from)
      |> to("person@example.com")
      |> subject("Reset your password")
      |> text_body("Hello")
      |> put_private(:client_options, plug: {Req.Test, @stub})

    assert {:ok, %{id: "<test-message@brevo>"}} = config[:adapter].deliver(email, config)

    assert_receive {:brevo_request, "POST", "/v3/smtp/email", headers, body}
    assert {"api-key", "brevo-test-key"} in headers

    payload = Jason.decode!(body)
    assert payload["sender"] == %{"name" => "Example Ops", "email" => "ops@example.org"}
    assert payload["to"] == [%{"email" => "person@example.com"}]
    assert payload["subject"] == "Reset your password"
  end
end
