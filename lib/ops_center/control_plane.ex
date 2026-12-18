defmodule OpsCenter.ControlPlane do
  @moduledoc """
  Shared macros and utilities for control-plane modules.

  Provides `with_repo/1` which wraps a block of Ash queries to route
  through `OpsCenter.ControlPlaneRepo` (a dedicated 5-connection DB
  pool isolated from user-traffic queries).

  ## Usage

      import OpsCenter.ControlPlane

      def perform(%Oban.Job{}) do
        with_repo do
          Ash.read(ProjectIntent, authorize?: false)
        end
      end
  """

  @doc """
  Activate the control-plane pool for the current process.

  Routes all `OpsCenter.Repo` queries through
  `OpsCenter.ControlPlaneRepo`. No-op when the pool is disabled
  (test environment — see config :control_plane_pool).

  Call this once per long-lived process (GenServer init, Oban
  worker perform) rather than per-query.
  """
  def activate_pool do
    if Application.get_env(:ops_center, :control_plane_pool, true) do
      OpsCenter.Repo.put_dynamic_repo(OpsCenter.ControlPlaneRepo)
    end

    :ok
  end

  @doc """
  Execute `block` with all `OpsCenter.Repo` queries routed through
  `OpsCenter.ControlPlaneRepo` for the current process.

  Resets the dynamic repo to `OpsCenter.Repo` after the block exits,
  even via an exception. No-op when the pool is disabled (test).
  """
  defmacro with_repo(do: block) do
    quote do
      if Application.get_env(:ops_center, :control_plane_pool, true) do
        OpsCenter.Repo.put_dynamic_repo(OpsCenter.ControlPlaneRepo)
      end

      try do
        unquote(block)
      after
        if Application.get_env(:ops_center, :control_plane_pool, true) do
          OpsCenter.Repo.put_dynamic_repo(OpsCenter.Repo)
        end
      end
    end
  end
end
