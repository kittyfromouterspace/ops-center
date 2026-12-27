defmodule OpsCenter.Domain.ContainerBindingEnvVarNameTest do
  @moduledoc """
  B-5396: an environment variable name with a space reached the database. The
  name ends up in the env file a VM boots from, so the resource accepts only
  letters, digits, underscores and hyphens (OpsCenter's own DEPLOY_KEY_<SLUG>
  names carry a slug, which may hold a hyphen).
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Factory

  @message "must contain only letters, digits, underscores and hyphens, and start with a letter or an underscore"

  defp create(project, name) do
    ContainerBinding.create_binding(
      %{project_slug: project.slug, env_var_name: name, secret_service: "svc", secret_key: "key"},
      authorize?: false
    )
  end

  setup do
    %{project: Factory.create!(:project)}
  end

  test "refuses names a shell would not accept", %{project: p} do
    for name <- ["MY VAR", "1ST", "-A", "A=B", "A.B", "A B=C", "$(id)", "A;B", "A\"B"] do
      assert {:error, error} = create(p, name)

      assert Enum.any?(error.errors, &(&1.field == :env_var_name and &1.message == @message)),
             name
    end
  end

  test "accepts ordinary names", %{project: p} do
    for name <- ["DATABASE_URL", "_private", "lower_case", "S3_KEY_2", "DEPLOY_KEY_MY-MISSION"] do
      assert {:ok, _} = create(p, name)
    end
  end

  test "update refuses a bad name too", %{project: p} do
    {:ok, binding} = create(p, "GOOD_NAME")

    assert {:error, error} =
             ContainerBinding.update_binding(binding, %{env_var_name: "BAD NAME"}, authorize?: false)

    assert Enum.any?(error.errors, &(&1.message == @message))
  end
end
