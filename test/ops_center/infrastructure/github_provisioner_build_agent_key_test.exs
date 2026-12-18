defmodule OpsCenter.Infrastructure.GitHubProvisionerBuildAgentKeyTest do
  @moduledoc """
  B-1206: a provisioned project's deploy key reaches the build VM through a
  `:bundle` binding on build_agent, not over SSH to a hard-coded (dead) host.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.GitHubProvisioner

  setup do
    Factory.create!(:project, %{slug: "build_agent"})
    :ok
  end

  defp build_agent_bindings do
    {:ok, bindings} = ContainerBinding.list_for_project("build_agent", authorize?: false)
    bindings
  end

  test "binds DEPLOY_KEY_<SLUG> on build_agent to the project's stored key" do
    assert :ok = GitHubProvisioner.bind_deploy_key_for_build_agent("newproj")

    assert [b] = Enum.filter(build_agent_bindings(), &(&1.env_var_name == "DEPLOY_KEY_NEWPROJ"))
    assert b.secret_service == "newproj"
    assert b.secret_key == "deploy_ssh_key"
    assert b.via == :bundle
  end

  test "is idempotent: re-provisioning keeps one binding" do
    assert :ok = GitHubProvisioner.bind_deploy_key_for_build_agent("newproj")
    assert :ok = GitHubProvisioner.bind_deploy_key_for_build_agent("newproj")

    assert 1 == Enum.count(build_agent_bindings(), &(&1.env_var_name == "DEPLOY_KEY_NEWPROJ"))
  end

  test "deprovisioning removes it, and removing a missing one is fine" do
    :ok = GitHubProvisioner.bind_deploy_key_for_build_agent("newproj")

    assert :ok = GitHubProvisioner.unbind_deploy_key_for_build_agent("newproj")
    refute Enum.any?(build_agent_bindings(), &(&1.env_var_name == "DEPLOY_KEY_NEWPROJ"))
    assert :ok = GitHubProvisioner.unbind_deploy_key_for_build_agent("newproj")
  end
end
