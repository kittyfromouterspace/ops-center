defmodule OpsCenter.Startup.ObanStarter do
  @moduledoc """
  B-1466 (OTP-01): starts Oban with the standby decision evaluated at START
  time, not at children-list-build time.

  The application's `children` list is built before
  `Supervisor.start_link/2` runs, so the old `{Oban, oban_opts(StandbyCheck.standby?())}`
  issued its `SELECT pg_is_in_recovery()` against a not-yet-started Repo and
  always fell back to "primary" via the rescue. This child starts AFTER
  `OpsCenter.Repo` in the supervision tree, so `StandbyCheck.standby?/0`
  queries a live Repo and the standby fallback is a real answer.
  """
  use Supervisor

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    children = [
      {Oban, OpsCenter.Application.oban_opts(OpsCenter.Startup.StandbyCheck.standby?())}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
