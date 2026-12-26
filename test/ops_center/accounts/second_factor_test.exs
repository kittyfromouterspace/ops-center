defmodule OpsCenter.Accounts.SecondFactorTest do
  @moduledoc """
  B-5393: one check of the second factor for sign-in (`/totp-verify`) and for
  the step-up prompt on a page. One rate limit covers both.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Accounts.AuthEvent
  alias OpsCenter.Accounts.BackupCode
  alias OpsCenter.Accounts.SecondFactor
  alias OpsCenter.Accounts.TOTP
  alias OpsCenter.Factory

  defp totp_user do
    secret = NimbleTOTP.secret()

    user =
      :user
      |> Factory.create!()
      |> Ash.Changeset.for_update(:enable_totp, %{totp_secret: secret}, authorize?: false)
      |> Ash.update!()

    {user, secret}
  end

  defp code(secret, seconds_ago \\ 0) do
    NimbleTOTP.verification_code(secret, time: System.os_time(:second) - seconds_ago)
  end

  defp backup_code(user, code) do
    BackupCode.create_code!(%{user_id: user.id, code_hash: TOTP.hash_backup_code(code)},
      authorize?: false
    )
  end

  defp events(user) do
    {:ok, events} = AuthEvent.list_for_user(user.id, authorize?: false)
    Enum.map(events, & &1.event_type)
  end

  test "a current or previous-window code is accepted as a code" do
    {user, secret} = totp_user()

    assert :ok = SecondFactor.verify(user, {:code, code(secret)})
    assert :ok = SecondFactor.verify(user, {:code, " #{code(secret, 30)} "})
    assert "totp_verified" in events(user)
  end

  test "a wrong code reports the attempts left and is logged" do
    {user, secret} = totp_user()

    assert {:error, :invalid, 4} = SecondFactor.verify(user, {:code, "000000"})
    assert {:error, :invalid, 3} = SecondFactor.verify(user, {:code, code(secret, 90)})
    assert "totp_failed" in events(user)
  end

  test "after five attempts everything is refused, a correct code included" do
    {user, secret} = totp_user()
    backup_code(user, "abcd2345")

    for left <- 4..0//-1 do
      assert {:error, :invalid, ^left} = SecondFactor.verify(user, {:code, "000000"})
    end

    assert {:error, :locked} = SecondFactor.verify(user, {:code, code(secret)})
    assert {:error, :locked} = SecondFactor.verify(user, {:backup_code, "abcd2345"})
    assert {:error, :locked} = SecondFactor.verify(user, {:any, code(secret)})
    assert "totp_locked" in events(user)
  end

  test "a backup code works once, and only as a backup code" do
    {user, _} = totp_user()
    backup_code(user, "abcd2345")

    assert {:error, :invalid, _} = SecondFactor.verify(user, {:code, "abcd2345"})
    assert :ok = SecondFactor.verify(user, {:backup_code, " ABCD2345 "})
    assert {:error, :invalid, _} = SecondFactor.verify(user, {:backup_code, "abcd2345"})
    assert "backup_code_used" in events(user)
  end

  test "another user's backup code is refused" do
    {user, _} = totp_user()
    {other, _} = totp_user()
    backup_code(other, "abcd2345")

    assert {:error, :invalid, _} = SecondFactor.verify(user, {:backup_code, "abcd2345"})
  end

  test ":any takes six digits as a code and anything else as a backup code" do
    {user, secret} = totp_user()
    backup_code(user, "abcd2345")

    assert :ok = SecondFactor.verify(user, {:any, code(secret)})
    assert :ok = SecondFactor.verify(user, {:any, "abcd2345"})
    assert {:error, :invalid, _} = SecondFactor.verify(user, {:any, ""})
  end

  test "a user without TOTP has no second factor" do
    user = Factory.create!(:user)

    assert {:error, :invalid, _} = SecondFactor.verify(user, {:code, "000000"})
    assert {:error, :invalid, _} = SecondFactor.verify(user, {:any, "000000"})
  end
end
