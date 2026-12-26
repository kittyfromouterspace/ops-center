defmodule OpsCenterWeb.StepUpTest do
  @moduledoc """
  B-5106: sensitive actions need a TOTP confirmation from the last 10 minutes.
  A script acting as the user (e.g. from a same-origin add-on page, see
  docs/addon-mounts-security.md) then meets a prompt instead of acting
  silently. Users without TOTP must set it up first (owner decision
  2026-12-21).
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Secret
  alias OpsCenterWeb.StepUp

  @secret %{"service" => "b5106svc", "key" => "B5106_KEY", "value" => "v", "description" => "d"}

  defp totp_admin do
    secret = NimbleTOTP.secret()

    user =
      create_admin()
      |> Ash.Changeset.for_update(:enable_totp, %{totp_secret: secret}, authorize?: false)
      |> Ash.update!(authorize?: false)

    {user, secret}
  end

  defp sign_in(conn, user, verified_at) do
    conn
    |> log_in_user(user)
    |> Plug.Conn.put_session(:totp_verified_at, verified_at)
  end

  defp now, do: System.os_time(:second)

  defp stored? do
    match?({:ok, %{}}, Secret.get_by_service_and_key("b5106svc", "B5106_KEY", authorize?: false))
  end

  describe "a guarded action" do
    test "with a stale confirmation is refused and asks for a fresh code", %{conn: conn} do
      {user, _} = totp_admin()

      for verified_at <- [now() - 3600, nil] do
        {:ok, view, _} = live(sign_in(conn, user, verified_at), "/secrets")
        render_hook(view, "save_secret", %{"secret" => @secret})

        {to, _flash} = assert_redirect(view)

        assert to ==
                 "/totp-verify?" <>
                   URI.encode_query(%{"step_up" => "1", "return_to" => "/secrets"})

        refute stored?()
      end
    end

    test "with a confirmation from the last 10 minutes runs", %{conn: conn} do
      {user, _} = totp_admin()
      {:ok, view, _} = live(sign_in(conn, user, now() - 60), "/secrets")

      render_hook(view, "save_secret", %{"secret" => @secret})
      assert stored?()
    end

    test "by a user without TOTP is refused until TOTP is set up", %{conn: conn} do
      user = create_admin()
      {:ok, view, _} = live(sign_in(conn, user, now()), "/secrets")

      render_hook(view, "save_secret", %{"secret" => @secret})

      {to, flash} = assert_redirect(view)
      assert to == "/security"
      assert flash["error"] =~ "two-factor"
      refute stored?()
    end
  end

  test "an unguarded event is not affected", %{conn: conn} do
    {user, _} = totp_admin()
    {:ok, view, _} = live(sign_in(conn, user, now() - 3600), "/secrets")

    assert is_binary(render_hook(view, "new_secret", %{}))
  end

  # B-5392: the code is confirmed on a controller page, which writes the
  # session itself. More cases in OpsCenterWeb.TotpControllerTest.
  describe "confirming" do
    test "step-up asks for a code even in a verified session, then returns with a fresh confirmation",
         %{conn: conn} do
      {user, secret} = totp_admin()
      conn = sign_in(conn, user, now() - 3600)

      page = get(conn, "/totp-verify?step_up=1&return_to=/secrets")
      assert html_response(page, 200) =~ ~s(action="/totp-verify")

      conn =
        post(conn, "/totp-verify", %{
          "code" => NimbleTOTP.verification_code(secret),
          "step_up" => "1",
          "return_to" => "/secrets"
        })

      assert redirected_to(conn) == "/secrets"
      assert_in_delta get_session(conn, :totp_verified_at), now(), 5
    end

    test "an unsafe return_to falls back to /", %{conn: _conn} do
      {user, secret} = totp_admin()

      for bad <- ["//evil.example/x", "https://evil.example", "/\\evil.example", "secrets"] do
        conn =
          build_conn()
          |> sign_in(user, now() - 3600)
          |> post("/totp-verify", %{
            "code" => NimbleTOTP.verification_code(secret),
            "step_up" => "1",
            "return_to" => bad
          })

        assert redirected_to(conn) == "/", bad
      end
    end
  end

  test "every guarded event exists in its LiveView" do
    for {view, events} <- StepUp.guarded(), event <- events do
      source = File.read!(view.module_info(:compile)[:source])
      assert source =~ ~s(handle_event("#{event}"), "#{inspect(view)} has no #{event}"
    end
  end
end
