defmodule OpsCenter.Accounts.UserRejectRevokesKeysTest do
  @moduledoc "B-1458 (SEC-07): rejecting a user revokes their user-backed API keys."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Factory

  test "reject_user revokes all of the user's live API keys" do
    user = Factory.create!(:user)
    key = ApiKey.create!(user.id, %{label: "pre-rejection"}, authorize?: false)

    user
    |> Ash.Changeset.for_update(:reject_user, %{}, authorize?: false)
    |> Ash.update!()

    reloaded = Ash.get!(ApiKey, key.id, authorize?: false)
    assert reloaded.revoked_at

    # The revoked key no longer authenticates: RequireApiAuth also enforces
    # the account status, covered by the review probe (SEC-07).
  end
end
