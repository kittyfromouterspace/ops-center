defmodule OpsCenter.Infrastructure.AnsibleRunner do
  @moduledoc """
  Legacy deployment runner. Self-deploy and rolling deploy have been replaced
  by the Build Agent pipeline. The `self_deploy/2` function is retained as a
  stub so that any remaining call-sites get an explicit error rather than a
  missing-function crash.
  """

  alias OpsCenter.PubSub.Broadcaster

  require Logger

  @doc """
  Deprecated — deployments now go through the Build Agent.
  Returns `{:error, :deprecated_use_build_agent}`.
  """
  def self_deploy(deployment_id, opts \\ []) do
    _ = opts

    Logger.warning("AnsibleRunner.self_deploy/2 called but is deprecated — use Build Agent")

    Broadcaster.broadcast(:deployments, deployment_id, %{
      event: :log_output,
      deployment_id: deployment_id,
      data: "==> self_deploy is deprecated; deployments now go through the Build Agent.\n"
    })

    {:error, :deprecated_use_build_agent}
  end
end
