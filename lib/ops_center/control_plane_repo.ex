defmodule OpsCenter.ControlPlaneRepo do
  use AshPostgres.Repo,
    otp_app: :ops_center

  @impl true
  def installed_extensions do
    OpsCenter.Repo.installed_extensions()
  end

  @impl true
  def min_pg_version do
    OpsCenter.Repo.min_pg_version()
  end
end
