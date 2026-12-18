defmodule OpsCenter.Accounts.SetHostAdminTest do
  @moduledoc """
  B-2831 (H9-P1): host-admin membership is admin-editable, and a host admin
  MUST carry a github_username — the Ansible host_admins role provisions
  github.com/<username>.keys from it, so a flag without an identity has
  nothing to provision from and must be rejected at the action, not at play
  time three hosts later.
  """

  use OpsCenter.DataCase, async: true

  alias OpsCenter.Factory

  defp set_host_admin(user, params) do
    user
    |> Ash.Changeset.for_update(:set_host_admin, params, authorize?: false)
    |> Ash.update()
  end

  test "flagging WITH a github_username stores both" do
    user = Factory.create!(:user, %{})

    assert {:ok, updated} =
             set_host_admin(user, %{ssh_host_admin: true, github_username: "example-admin"})

    assert updated.ssh_host_admin == true
    assert updated.github_username == "example-admin"
  end

  test "a host admin WITHOUT a github_username is rejected at the action" do
    user = Factory.create!(:user, %{})

    assert {:error, errors} = set_host_admin(user, %{ssh_host_admin: true})
    assert errors_on_github_username?(errors)
  end

  test "clearing the flag is allowed (off-boarding)" do
    user = Factory.create!(:admin, %{ssh_host_admin: true, github_username: "seitsu"})

    assert {:ok, updated} = set_host_admin(user, %{ssh_host_admin: false})
    assert updated.ssh_host_admin == false
  end

  defp errors_on_github_username?(%Ash.Error.Invalid{errors: errors}) do
    Enum.any?(errors, fn e -> e.field && e.field in [:github_username, nil] end)
  rescue
    _ -> false
  end
end
