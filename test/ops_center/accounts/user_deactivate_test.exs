defmodule OpsCenter.Accounts.UserDeactivateTest do
  @moduledoc """
  B-5399: an admin can deactivate an active user. Deactivation ends what the
  account can do: its API keys, its stored session tokens and its OAuth
  refresh tokens are revoked. An admin cannot deactivate themself, and the
  last active admin cannot be deactivated or lose the admin role.
  """
  use OpsCenter.DataCase, async: false

  alias AshAuthentication.Jwt
  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Accounts.OauthRefreshToken
  alias OpsCenter.Accounts.User
  alias OpsCenter.Factory

  defp reload(user), do: Ash.get!(User, user.id, authorize?: false)

  describe "deactivate" do
    test "an admin deactivates another user" do
      admin = Factory.create!(:admin, %{platform_role: :admin})
      user = Factory.create!(:user)

      assert {:ok, deactivated} = User.deactivate(user, actor: admin)
      assert deactivated.status == :deactivated
      assert reload(user).status == :deactivated
    end

    test "revokes the user's API keys" do
      admin = Factory.create!(:admin, %{platform_role: :admin})
      user = Factory.create!(:user)
      key = ApiKey.create!(user.id, %{label: "before"}, authorize?: false)

      User.deactivate!(user, actor: admin)

      assert Ash.get!(ApiKey, key.id, authorize?: false).revoked_at
    end

    test "revokes the user's stored session tokens" do
      admin = Factory.create!(:admin, %{platform_role: :admin})
      user = Factory.create!(:user)
      {:ok, token, _claims} = Jwt.token_for_user(user)
      assert {:ok, _, _} = Jwt.verify(token, User)

      User.deactivate!(user, actor: admin)

      assert :error = Jwt.verify(token, User)
    end

    test "revokes the user's OAuth refresh tokens" do
      admin = Factory.create!(:admin, %{platform_role: :admin})
      user = Factory.create!(:user)
      other = Factory.create!(:user)

      issue = fn owner ->
        OauthRefreshToken
        |> Ash.Changeset.for_create(
          :issue,
          %{
            chain_id: Ash.UUIDv7.generate(),
            token_hash: "hash-#{System.unique_integer([:positive])}",
            client_id: Ash.UUIDv7.generate(),
            user_id: owner.id,
            scope: "api",
            resource_uri: "https://ops.example.org/api",
            expires_at: DateTime.shift(DateTime.utc_now(), hour: 1)
          },
          authorize?: false
        )
        |> Ash.create!()
      end

      mine = issue.(user)
      theirs = issue.(other)

      User.deactivate!(user, actor: admin)

      assert Ash.get!(OauthRefreshToken, mine.id, authorize?: false).revoked_at
      assert is_nil(Ash.get!(OauthRefreshToken, theirs.id, authorize?: false).revoked_at)
    end

    test "leaves other users' tokens and keys alone" do
      admin = Factory.create!(:admin, %{platform_role: :admin})
      user = Factory.create!(:user)
      other = Factory.create!(:user)
      key = ApiKey.create!(other.id, %{label: "other"}, authorize?: false)
      {:ok, token, _claims} = Jwt.token_for_user(other)

      User.deactivate!(user, actor: admin)

      assert is_nil(Ash.get!(ApiKey, key.id, authorize?: false).revoked_at)
      assert {:ok, _, _} = Jwt.verify(token, User)
    end

    test "an admin cannot deactivate themself" do
      admin = Factory.create!(:admin, %{platform_role: :admin})
      _second = Factory.create!(:admin, %{platform_role: :admin})

      assert {:error, error} = User.deactivate(admin, actor: admin)
      assert Exception.message(error) =~ "your own account"
      assert reload(admin).status == :active
    end

    test "the last active admin cannot be deactivated" do
      admin = Factory.create!(:admin, %{platform_role: :admin})
      # A second admin who is no longer active does not count.
      second = Factory.create!(:admin, %{platform_role: :admin})
      User.deactivate!(second, actor: admin)

      assert {:error, error} = User.deactivate(admin, authorize?: false)
      assert Exception.message(error) =~ "last active admin"
      assert reload(admin).status == :active
    end

    test "a user who is not an admin cannot deactivate anyone" do
      user = Factory.create!(:user)
      target = Factory.create!(:user)

      assert {:error, %Ash.Error.Forbidden{}} = User.deactivate(target, actor: user)
      assert reload(target).status == :active
    end

    test "reactivating restores the account but not its API keys" do
      admin = Factory.create!(:admin, %{platform_role: :admin})
      user = Factory.create!(:user)
      key = ApiKey.create!(user.id, %{label: "before"}, authorize?: false)
      User.deactivate!(user, actor: admin)

      assert {:ok, active} = User.approve_user(reload(user), actor: admin)
      assert active.status == :active
      assert Ash.get!(ApiKey, key.id, authorize?: false).revoked_at
    end
  end

  describe "set_role" do
    test "the last active admin cannot lose the admin role" do
      admin = Factory.create!(:admin, %{platform_role: :admin})

      assert {:error, error} = User.set_role(admin, :user, actor: admin)
      assert Exception.message(error) =~ "last active admin"
      assert reload(admin).platform_role == :admin
    end

    test "an admin can give up the role when another active admin exists" do
      admin = Factory.create!(:admin, %{platform_role: :admin})
      _second = Factory.create!(:admin, %{platform_role: :admin})

      assert {:ok, demoted} = User.set_role(admin, :user, actor: admin)
      assert demoted.platform_role == :user
    end
  end
end
