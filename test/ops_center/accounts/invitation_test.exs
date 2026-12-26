defmodule OpsCenter.Accounts.InvitationTest do
  @moduledoc """
  B-5405: an invited operator got only an email-confirmation link and never a
  way to choose a password. The invitation is now a set-password link.

  Not async: one test swaps the mailer adapter.
  """
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureLog
  import Swoosh.TestAssertions

  alias Ash.Error.Forbidden
  alias AshAuthentication.Info
  alias AshAuthentication.Jwt
  alias AshAuthentication.Strategy
  alias OpsCenter.Accounts.User
  alias OpsCenter.Factory

  require Ash.Query

  @password "a-password-they-chose-1"

  defp admin do
    admin = Factory.create!(:admin, %{platform_role: :admin})
    assert_email_sent()
    admin
  end

  defp plain_user do
    user = Factory.create!(:user)
    assert_email_sent()
    user
  end

  defp address, do: "invited#{System.unique_integer([:positive])}@example.com"

  defp invite!(email, admin) do
    user = User.invite!(email, actor: admin)
    token = invitation_token()
    {user, token}
  end

  # The token in the one invitation mail that was just delivered.
  defp invitation_token do
    assert_received {:email, %Swoosh.Email{subject: subject, text_body: body}}
    assert subject =~ "invited"
    assert [_, token] = Regex.run(~r{/password-reset/([\w.\-]+)}, body)
    token
  end

  defp accept(token, password \\ @password) do
    strategy = Info.strategy!(User, :password)

    Strategy.action(
      strategy,
      :reset,
      %{
        "reset_token" => token,
        "password" => password,
        "password_confirmation" => password
      },
      []
    )
  end

  defp sign_in(email, password) do
    strategy = Info.strategy!(User, :password)

    Strategy.action(
      strategy,
      :sign_in,
      %{"email" => to_string(email), "password" => password},
      []
    )
  end

  defp reload(user), do: Ash.get!(User, user.id, authorize?: false)

  defp exists?(email) do
    User |> Ash.Query.filter(email == ^email) |> Ash.exists?(authorize?: false)
  end

  describe "invite" do
    test "creates an account without a password and sends one mail, the invitation" do
      email = address()
      user = User.invite!(email, actor: admin())

      assert to_string(user.email) == email
      assert is_nil(reload(user).hashed_password)
      assert is_nil(user.confirmed_at)

      assert_email_sent(fn mail ->
        assert mail.to == [{"", email}]
        assert mail.subject =~ "invited"
        refute mail.text_body =~ "/confirm_new_user/"
        assert mail.text_body =~ ~r{/password-reset/[\w.\-]+}
      end)

      refute_email_sent()
    end

    test "is for admins only" do
      email = address()

      assert {:error, %Forbidden{}} = User.invite(email, actor: plain_user())
      assert {:error, %Forbidden{}} = User.invite(email, actor: nil)

      refute exists?(email)
      refute_email_sent()
    end

    test "fails and creates nothing when the mail cannot be delivered" do
      email = address()
      admin = admin()

      config = Application.fetch_env!(:ops_center, OpsCenter.Mailer)
      Application.put_env(:ops_center, OpsCenter.Mailer, adapter: OpsCenter.FailingMailAdapter)
      on_exit(fn -> Application.put_env(:ops_center, OpsCenter.Mailer, config) end)

      log = capture_log(fn -> assert {:error, _} = User.invite(email, actor: admin) end)

      refute exists?(email)
      refute log =~ email
      refute log =~ "/password-reset/"
    end

    test "the account cannot sign in before a password is chosen" do
      email = address()
      {_user, _token} = invite!(email, admin())

      for guess <- ["", "password", "Password123!"] do
        assert {:error, _} = sign_in(email, guess)
      end
    end
  end

  describe "the invitation link" do
    test "sets the chosen password, confirms the address and allows password sign-in" do
      email = address()
      {user, token} = invite!(email, admin())

      assert {:ok, accepted} = accept(token)
      assert accepted.id == user.id

      user = reload(user)
      assert user.hashed_password
      assert user.confirmed_at

      assert {:ok, signed_in} = sign_in(email, @password)
      assert signed_in.id == user.id
      assert {:error, _} = sign_in(email, "not-" <> @password)
    end

    test "works once" do
      email = address()
      {_user, token} = invite!(email, admin())

      assert {:ok, _} = accept(token)
      assert {:error, _} = accept(token, "another-password-2")

      assert {:ok, _} = sign_in(email, @password)
      assert {:error, _} = sign_in(email, "another-password-2")
    end

    test "is refused after it expires" do
      email = address()
      {user, _token} = invite!(email, admin())

      {:ok, expired, _claims} =
        Jwt.token_for_user(user, %{"act" => :reset_password_with_token}, token_lifetime: {-1, :hours})

      assert {:error, _} = accept(expired)
      assert is_nil(reload(user).hashed_password)
    end

    test "changes the invited account only" do
      admin = admin()
      {one, token_one} = invite!(address(), admin)
      {two, _token_two} = invite!(address(), admin)

      assert {:ok, accepted} = accept(token_one)
      assert accepted.id == one.id

      two = reload(two)
      assert is_nil(two.hashed_password)
      assert is_nil(two.confirmed_at)
      assert {:error, _} = sign_in(two.email, @password)
    end
  end

  describe "resend_invitation" do
    test "sends a new invitation while the address is unconfirmed" do
      email = address()
      admin = admin()
      {user, first} = invite!(email, admin)

      assert {:ok, _} = User.resend_invitation(user, actor: admin)
      second = invitation_token()
      refute_email_sent()

      assert second != first
      assert {:ok, _} = accept(second)
    end

    test "is refused once the operator has chosen a password" do
      admin = admin()
      {user, token} = invite!(address(), admin)
      assert {:ok, _} = accept(token)

      assert {:error, %Ash.Error.Invalid{}} = User.resend_invitation(reload(user), actor: admin)
      refute_email_sent()
    end

    test "is for admins only" do
      {user, _token} = invite!(address(), admin())

      assert {:error, %Forbidden{}} = User.resend_invitation(user, actor: plain_user())
      refute_email_sent()
    end
  end
end
