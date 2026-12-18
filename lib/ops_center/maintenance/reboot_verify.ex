defmodule OpsCenter.Maintenance.RebootVerify do
  @moduledoc """
  B-1539 slice 4b: verify a scheduled host reboot actually happened and the
  host came back — a NEW boot_id (the only proof; uptime and "fusebox answers"
  are both satisfied by a daemon restart) and every replica on the host
  heartbeating healthy after it. Polls every 30 s via snooze; the logic and the
  lease release live in `Maintenance.Dispatcher.verify_reboot/2`.
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  alias OpsCenter.Maintenance.Dispatcher

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case Dispatcher.verify_reboot(args) do
      :pending -> {:snooze, 30}
      :verified -> :ok
      {:failed, _reason} -> :ok
    end
  end
end
