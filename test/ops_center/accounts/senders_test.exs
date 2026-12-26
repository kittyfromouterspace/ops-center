defmodule OpsCenter.Accounts.SendersTest do
  @moduledoc """
  B-5406: AshAuthentication matches `:ok` on a sender's return value. The
  senders returned Swoosh's delivery metadata, and the password reset request
  crashed for every address that had an account, and only for those.

  Not async: the failing-provider tests swap the mailer adapter.
  """
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureLog
  import Swoosh.TestAssertions

  alias OpsCenter.Accounts.User
  alias OpsCenter.Accounts.User.Senders.SendMagicLinkEmail
  alias OpsCenter.Accounts.User.Senders.SendNewUserConfirmationEmail
  alias OpsCenter.Accounts.User.Senders.SendPasswordResetEmail
  alias OpsCenter.Factory

  @unknown "nobody@example.invalid"

  defp request(action, email) do
    User
    |> Ash.ActionInput.for_action(action, %{email: email}, authorize?: false)
    |> Ash.run_action()
  end

  defp user_without_mail do
    user = Factory.create!(:user)
    # Creating the user sent the confirmation mail; start from an empty inbox.
    assert_email_sent()
    user
  end

  defp with_failing_provider(fun) do
    config = Application.fetch_env!(:ops_center, OpsCenter.Mailer)
    Application.put_env(:ops_center, OpsCenter.Mailer, adapter: OpsCenter.FailingMailAdapter)
    on_exit(fn -> Application.put_env(:ops_center, OpsCenter.Mailer, config) end)
    fun.()
  end

  describe "request actions" do
    for action <- [:request_password_reset_token, :request_magic_link] do
      test "#{action} for an existing user succeeds and delivers one mail" do
        user = user_without_mail()

        assert :ok = request(unquote(action), user.email)

        assert_email_sent(to: to_string(user.email))
        refute_email_sent()
      end

      test "#{action} for an unknown address succeeds and delivers nothing" do
        assert :ok = request(unquote(action), @unknown)
        refute_email_sent()
      end

      test "#{action} answers the same when the mail provider fails" do
        user = user_without_mail()

        with_failing_provider(fn ->
          log =
            capture_log(fn ->
              assert request(unquote(action), user.email) == request(unquote(action), @unknown)
              assert :ok = request(unquote(action), user.email)
            end)

          assert log =~ "delivery failed"
          refute log =~ to_string(user.email)
        end)
      end
    end
  end

  describe "confirmation" do
    test "creating a user delivers one confirmation mail" do
      user = Factory.create!(:user)

      assert_email_sent(to: to_string(user.email))
      refute_email_sent()
    end
  end

  describe "send/3" do
    setup do
      %{user: user_without_mail()}
    end

    test "every sender returns :ok after delivery", %{user: user} do
      assert :ok = SendPasswordResetEmail.send(user, "token", [])
      assert :ok = SendMagicLinkEmail.send(user, "token", [])
      assert :ok = SendMagicLinkEmail.send(to_string(user.email), "token", [])
      assert :ok = SendNewUserConfirmationEmail.send(user, "token", [])
    end

    test "the request senders return :ok when the provider fails; the log names neither address nor token",
         %{user: user} do
      with_failing_provider(fn ->
        log =
          capture_log(fn ->
            assert :ok = SendPasswordResetEmail.send(user, "secret-token", [])
            assert :ok = SendMagicLinkEmail.send(user, "secret-token", [])
          end)

        assert log =~ "delivery failed"
        refute log =~ "secret-token"
        refute log =~ to_string(user.email)
      end)
    end

    test "the confirmation sender reports a failed delivery", %{user: user} do
      with_failing_provider(fn ->
        log =
          capture_log(fn ->
            assert {:error, :delivery_failed} =
                     SendNewUserConfirmationEmail.send(user, "secret-token", [])
          end)

        refute log =~ "secret-token"
        refute log =~ to_string(user.email)
      end)
    end
  end
end
