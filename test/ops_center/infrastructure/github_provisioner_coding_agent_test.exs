defmodule OpsCenter.Infrastructure.GitHubProvisionerCodingAgentTest do
  use ExUnit.Case, async: false

  alias OpsCenter.Infrastructure.GitHubProvisioner

  test "the coding-agent project slug is neutral by default and configurable" do
    previous = Application.fetch_env(:ops_center, :coding_agent_project_slug)
    Application.delete_env(:ops_center, :coding_agent_project_slug)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:ops_center, :coding_agent_project_slug, v)
        :error -> Application.delete_env(:ops_center, :coding_agent_project_slug)
      end
    end)

    assert GitHubProvisioner.agent_project_slug() == "coding_agent"

    Application.put_env(:ops_center, :coding_agent_project_slug, "my_agent")
    assert GitHubProvisioner.agent_project_slug() == "my_agent"
  end
end
