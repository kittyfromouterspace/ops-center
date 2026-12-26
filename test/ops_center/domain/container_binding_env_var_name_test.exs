defmodule OpsCenter.Domain.ContainerBindingEnvVarNameTest do
  @moduledoc """
  B-5396: an environment variable name with a space reached the database. The
  name ends up in the env file a VM boots from, so the resource accepts only
  what a shell accepts as a variable name.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Factory

  @message "must contain only letters, digits and underscores, and not start with a digit"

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
    for name <- ["MY VAR", "1ST", "A-B", "A=B", "A.B", "$(id)"] do
      assert {:error, error} = create(p, name)

      assert Enum.any?(error.errors, &(&1.field == :env_var_name and &1.message == @message)),
             name
    end
  end

  test "accepts ordinary names", %{project: p} do
    for name <- ["DATABASE_URL", "_private", "lower_case", "S3_KEY_2"] do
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
