defmodule OpsCenterWeb.UsersInviteTest do
  @moduledoc """
  B-5405: inviting an operator on /users sends an invitation with a
  choose-your-password link, and the page says so.

  Not async: one test swaps the mailer adapter.
  """
  use OpsCenterWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Swoosh.TestAssertions

  alias OpsCenter.Accounts.User

  require Ash.Query

  defp admin_conn(conn) do
    admin = create_admin(%{platform_role: :admin})
    assert_email_sent()
    {log_in_user_confirmed(conn, admin), admin}
  end

  defp address, do: "invited#{System.unique_integer([:positive])}@example.com"

  defp find(email) do
    User |> Ash.Query.filter(email == ^email) |> Ash.read_one!(authorize?: false)
  end

  defp invite(view, email, role \\ "user") do
    render_click(view, "show_invite", %{})

    view
    |> form("#invite-form", %{"invite" => %{"email" => email, "role" => role}})
    |> render_submit()
  end

  test "the invite form explains what the operator receives", %{conn: conn} do
    {conn, _} = admin_conn(conn)
    {:ok, view, _} = live(conn, "/users")

    html = render_click(view, "show_invite", %{})

    assert has_element?(view, "#invite-form")
    assert has_element?(view, "#invite-help")
    refute html =~ "temporary passphrase"
  end

  test "inviting sends the invitation and says so", %{conn: conn} do
    {conn, _} = admin_conn(conn)
    {:ok, view, _} = live(conn, "/users")
    email = address()

    html = invite(view, email, "admin")

    assert_email_sent(fn mail ->
      assert mail.to == [{"", email}]
      assert mail.text_body =~ "/password-reset/"
    end)

    refute_email_sent()

    user = find(email)
    assert user.status == :active
    assert user.platform_role == :admin
    assert is_nil(user.hashed_password)

    assert html =~ "Invitation sent to #{email}"
    assert has_element?(view, "#resend-invitation-#{user.id}")
  end

  test "a failed delivery is reported and creates no operator", %{conn: conn} do
    {conn, _} = admin_conn(conn)
    {:ok, view, _} = live(conn, "/users")
    email = address()

    config = Application.fetch_env!(:ops_center, OpsCenter.Mailer)
    Application.put_env(:ops_center, OpsCenter.Mailer, adapter: OpsCenter.FailingMailAdapter)
    on_exit(fn -> Application.put_env(:ops_center, OpsCenter.Mailer, config) end)

    {html, _log} = with_log(fn -> invite(view, email) end)

    assert html =~ "could not be sent"
    assert is_nil(find(email))
  end

  test "an address that already has an account is reported", %{conn: conn} do
    {conn, admin} = admin_conn(conn)
    {:ok, view, _} = live(conn, "/users")

    html = invite(view, to_string(admin.email))

    assert html =~ "already has an account"
    refute_email_sent()
  end

  test "resend is offered for unconfirmed operators only, and sends a new mail", %{conn: conn} do
    {conn, admin} = admin_conn(conn)
    invited = User.invite!(address(), actor: admin)
    User.approve_user!(invited, actor: admin)
    assert_email_sent()

    confirmed = create_user()
    assert_email_sent()

    confirmed =
      confirmed
      |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now())
      |> OpsCenter.Repo.update!()

    {:ok, view, _} = live(conn, "/users")

    assert has_element?(view, "#resend-invitation-#{invited.id}")
    refute has_element?(view, "#resend-invitation-#{confirmed.id}")

    html = view |> element("#resend-invitation-#{invited.id}") |> render_click()

    assert html =~ "Invitation sent to #{invited.email}"
    assert_email_sent(fn mail -> assert mail.to == [{"", to_string(invited.email)}] end)
  end

  test "with a stale confirmation neither inviting nor resending runs", %{conn: conn} do
    {conn, admin} = admin_conn(conn)
    invited = User.invite!(address(), actor: admin)
    assert_email_sent()
    conn = Plug.Conn.put_session(conn, :totp_verified_at, System.os_time(:second) - 3600)
    email = address()

    {:ok, view, _} = live(conn, "/users")
    render_hook(view, "create_user", %{"invite" => %{"email" => email, "role" => "user"}})
    assert has_element?(view, "#step-up-prompt")
    refute_redirected(view)

    {:ok, view, _} = live(conn, "/users")
    render_hook(view, "resend_invitation", %{"id" => invited.id})
    assert has_element?(view, "#step-up-prompt")
    refute_redirected(view)

    assert is_nil(find(email))
    refute_email_sent()
  end
end
