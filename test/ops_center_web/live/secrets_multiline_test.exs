defmodule OpsCenterWeb.SecretsMultilineTest do
  @moduledoc """
  B-5116: the secrets form keeps a pasted key's line breaks. A single-line
  input dropped them, so a deploy key reached the build agent as one line and
  OpenSSH refused it.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Test.FakePem

  defp admin_conn(conn) do
    user =
      create_admin()
      |> Ash.Changeset.for_update(:enable_totp, %{totp_secret: NimbleTOTP.secret()}, authorize?: false)
      |> Ash.update!(authorize?: false)

    conn
    |> log_in_user(user)
    |> Plug.Conn.put_session(:totp_verified_at, System.os_time(:second))
  end

  defp stored(key) do
    case Secret.get_by_service_and_key("b5116svc", key,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{encrypted_value: enc}} -> OpsCenter.Vault.decrypt!(enc)
      _ -> nil
    end
  end

  defp save(view, key, value) do
    render_hook(view, "save_secret", %{
      "secret" => %{"service" => "b5116svc", "key" => key, "value" => value, "description" => ""}
    })
  end

  test "the value field is a multi-line field", %{conn: conn} do
    {:ok, view, _} = live(admin_conn(conn), "/secrets")
    html = render_click(view, "new_secret", %{})
    assert html =~ ~r/<textarea[^>]*name="secret\[value\]"/
    refute html =~ ~r/<input[^>]*name="secret\[value\]"/
  end

  test "a key sent with CRLF is stored with its line breaks as LF", %{conn: conn} do
    {:ok, view, _} = live(admin_conn(conn), "/secrets")
    key = FakePem.openssh_key()
    save(view, "DEPLOY_KEY", String.replace(key, "\n", "\r\n"))
    # The secret's string argument trims the final newline; the build agent
    # adds it back when it writes the key file.
    assert stored("DEPLOY_KEY") == String.trim_trailing(key)
  end

  test "a key that lost its line breaks is refused, with the reason, and not stored", %{
    conn: conn
  } do
    {:ok, view, _} = live(admin_conn(conn), "/secrets")
    html = save(view, "BROKEN_KEY", String.replace(FakePem.openssh_key(), "\n", ""))
    assert html =~ "line breaks"
    assert stored("BROKEN_KEY") == nil
  end
end
