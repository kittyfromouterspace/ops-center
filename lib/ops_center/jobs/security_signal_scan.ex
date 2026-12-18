defmodule OpsCenter.Jobs.SecuritySignalScan do
  @moduledoc """
  B-2484: watch VictoriaLogs for the host security context Fusebox does not
  ship as events — sshd operator access, Ansible runs, sshd auth-failure
  bursts — and emit the signals the benign_change hint and the correlator
  consume. Every 10 min, leader-only. See `OpsCenter.Insight.SecuritySignals`.
  """

  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 550]

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    if OpsCenter.Monitoring.LeaderElection.leader?() do
      count = OpsCenter.Insight.SecuritySignals.scan(DateTime.utc_now())
      if count > 0, do: Logger.info("SecuritySignalScan: emitted #{count} signal(s)")
      :ok
    else
      :ok
    end
  rescue
    e ->
      Logger.warning("SecuritySignalScan failed: #{Exception.message(e)}")
      :ok
  end
end
