defmodule OpsCenter.ControlPlane.EnvBuilderInternalTokenBindingTest do
  @moduledoc """
  The shared internal bearer could not be rotated. `heartbeat_map/3`
  is merged after the bindings and writes `INTERNAL_API_TOKEN` from the
  RUNNING ops_center's own OS env, so ops_center handed its old value back to
  itself on every env build and a new value in the binding never arrived.

  An explicit `INTERNAL_API_TOKEN` binding is the source of truth: it wins.
  Before a rotation the binding and the process env hold the same value, so
  the env output does not move a byte (no restart wave).
  """
  # Mutates the OS env read by EnvBuilder.
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory

  setup do
    saved = for k <- ~w(INTERNAL_API_TOKEN HEARTBEAT_TOKEN), do: {k, System.get_env(k)}
    System.put_env("INTERNAL_API_TOKEN", "value-the-running-process-has")
    System.delete_env("HEARTBEAT_TOKEN")

    on_exit(fn ->
      for {k, v} <- saved, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    project =
      Factory.create!(:project, %{slug: "ops_center", database_name: "ops_center", port: 4000})

    %{project: project}
  end

  defp bind_internal_token(value) do
    :ok = Secret.set_secret("ops_center", "internal_api_token", value, "d", authorize?: false)

    {:ok, _} =
      ContainerBinding.create_binding(
        %{
          project_slug: "ops_center",
          env_var_name: "INTERNAL_API_TOKEN",
          secret_service: "ops_center",
          secret_key: "internal_api_token",
          via: :env_file
        },
        authorize?: false
      )
  end

  test "a rotated INTERNAL_API_TOKEN binding reaches the env, not the running process's value", %{
    project: project
  } do
    bind_internal_token("the-rotated-value")

    assert EnvBuilder.build_map(project, "server1")["INTERNAL_API_TOKEN"] == "the-rotated-value"
  end

  test "before a rotation binding and process agree, and the output is unchanged", %{
    project: project
  } do
    bind_internal_token("value-the-running-process-has")

    assert EnvBuilder.build_map(project, "server1")["INTERNAL_API_TOKEN"] ==
             "value-the-running-process-has"
  end

  test "without a binding the running process's value is still used", %{project: project} do
    assert EnvBuilder.build_map(project, "server1")["INTERNAL_API_TOKEN"] ==
             "value-the-running-process-has"
  end
end
