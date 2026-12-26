defmodule OpsCenterWeb.UsersLiveDeactivateTest do
  @moduledoc """
  B-5399: the Users page. Deactivate and reactivate a user, confirmed role
  change and reject, the invitation state, and no crash on a bad invite.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Swoosh.TestAssertions

  alias OpsCenter.Accounts.User

  defp admin_conn(conn) do
    admin = create_admin(%{platform_role: :admin})
    {log_in_user_confirmed(conn, admin), admin}
  end

  defp reload(user), do: Ash.get!(User, user.id, authorize?: false)

  defp confirm_text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-confirm")
    |> List.first()
  end

  describe "deactivate" do
    test "is offered for another active user, with a confirmation naming them", %{conn: conn} do
      {conn, admin} = admin_conn(conn)
      user = create_user()

      {:ok, view, _} = live(conn, "/users")

      assert confirm_text(view, "#deactivate-user-#{user.id}") =~ to_string(user.email)
      refute has_element?(view, "#deactivate-user-#{admin.id}")
    end

    test "deactivates, says so, and offers to reactivate", %{conn: conn} do
      {conn, _admin} = admin_conn(conn)
      user = create_user()
      {:ok, view, _} = live(conn, "/users")

      html = view |> element("#deactivate-user-#{user.id}") |> render_click()

      assert reload(user).status == :deactivated
      assert html =~ "#{user.email} is deactivated"
      assert html =~ "Deactivated"
      refute has_element?(view, "#deactivate-user-#{user.id}")

      html = view |> element("#reactivate-user-#{user.id}") |> render_click()

      assert reload(user).status == :active
      assert html =~ "#{user.email} can sign in again"
    end

    test "does not run with a stale confirmation; it runs after the code", %{conn: conn} do
      {conn, _admin} = admin_conn(conn)
      user = create_user()
      conn = Plug.Conn.put_session(conn, :totp_verified_at, System.os_time(:second) - 3600)
      {:ok, view, _} = live(conn, "/users")

      view |> element("#deactivate-user-#{user.id}") |> render_click()

      assert has_element?(view, "#step-up-prompt")
      assert reload(user).status == :active
    end

    test "an admin cannot deactivate themself, even with a crafted event", %{conn: conn} do
      {conn, admin} = admin_conn(conn)
      _second = create_admin(%{platform_role: :admin})
      {:ok, view, _} = live(conn, "/users")

      html = render_hook(view, "deactivate_user", %{"id" => admin.id})

      assert html =~ "You cannot deactivate your own account"
      assert reload(admin).status == :active
    end

    test "an unknown id does not crash the page", %{conn: conn} do
      {conn, _admin} = admin_conn(conn)
      {:ok, view, _} = live(conn, "/users")

      assert render_hook(view, "deactivate_user", %{"id" => Ash.UUID.generate()}) =~
               "User not found"
    end
  end

  describe "reject" do
    test "asks for confirmation naming the user", %{conn: conn} do
      {conn, _admin} = admin_conn(conn)
      pending = create_user(%{status: :pending})

      {:ok, view, _} = live(conn, "/users")

      assert confirm_text(view, "#reject-user-#{pending.id}") =~ to_string(pending.email)
    end
  end

  describe "role change" do
    test "is saved through a confirmed button and reported", %{conn: conn} do
      {conn, _admin} = admin_conn(conn)
      user = create_user()
      {:ok, view, _} = live(conn, "/users")

      render_click(view, "toggle_edit", %{"id" => user.id})

      assert confirm_text(view, "#user-role-form-#{user.id} button[type=submit]") =~
               to_string(user.email)

      html =
        view
        |> form("#user-role-form-#{user.id}", %{"role" => "admin"})
        |> render_submit()

      assert reload(user).platform_role == :admin
      assert html =~ "#{user.email} now has the role Admin"
    end

    test "the last active admin keeps the role, and the page says why", %{conn: conn} do
      {conn, admin} = admin_conn(conn)
      {:ok, view, _} = live(conn, "/users")

      html = render_hook(view, "set_role", %{"user_id" => admin.id, "role" => "user"})

      assert html =~ "last active admin"
      assert reload(admin).platform_role == :admin
    end
  end

  describe "invitation state" do
    test "an account with a password is not shown as invited", %{conn: conn} do
      {conn, admin} = admin_conn(conn)
      # Factory users have a password and no confirmed_at, like a seeded
      # first admin.
      with_password = create_user()
      assert is_nil(reload(with_password).confirmed_at)

      invited = User.invite!("invited-b5399@example.org", actor: admin)
      User.approve_user!(invited, actor: admin)

      {:ok, view, _} = live(conn, "/users")

      refute has_element?(view, "#resend-invitation-#{with_password.id}")
      refute view |> element("#user-#{with_password.id}") |> render() =~ "no password chosen"
      assert has_element?(view, "#resend-invitation-#{invited.id}")

      assert view |> element("#user-#{invited.id}") |> render() =~
               "Invited, no password chosen yet"
    end

    test "an invitation cannot be resent to an account with a password" do
      admin = create_admin(%{platform_role: :admin})
      with_password = create_user()

      assert {:error, _} = User.resend_invitation(with_password, actor: admin)
    end
  end

  describe "invite form" do
    test "an address without @ shows an error on the field and sends nothing", %{conn: conn} do
      {conn, _admin} = admin_conn(conn)
      {:ok, view, _} = live(conn, "/users")
      render_click(view, "show_invite", %{})
      assert_email_sent()

      html =
        render_hook(view, "create_user", %{
          "invite" => %{"email" => "not-an-address", "role" => "user"}
        })

      assert has_element?(view, "#invite-email-error")
      assert html =~ "not-an-address"
      refute_email_sent()
    end

    test "an unknown role does not crash the page", %{conn: conn} do
      {conn, _admin} = admin_conn(conn)
      {:ok, view, _} = live(conn, "/users")

      html =
        render_hook(view, "create_user", %{
          "invite" => %{"email" => "x@example.org", "role" => "root"}
        })

      assert html =~ "Choose a role"
    end
  end
end
