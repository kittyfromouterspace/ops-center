defmodule OpsCenter.Maintenance.RebootWaveWorker do
  @moduledoc """
  B-3042: advances the active reboot wave one step per tick
  (`Maintenance.RebootWave.tick/1`). Idle — a single indexed read — when no
  wave is active, so it is safe to run every 2 minutes. Real reboots inside a
  wave stay fenced by the Dispatcher (fleet lease, `REBOOT_RUNG_MODE`).
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 90, states: [:available, :scheduled, :executing]]

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    case OpsCenter.Maintenance.RebootWave.tick(DateTime.utc_now()) do
      :idle -> :ok
      wave -> Logger.info("RebootWave tick #{wave.id}: #{wave.status}")
    end

    :ok
  end
end
