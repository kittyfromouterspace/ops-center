defmodule OpsCenter.Jobs.ObjectStoreProbe do
  @moduledoc """
  B-2524: probe every project bucket once a minute (see
  `OpsCenter.Monitoring.ObjectStoreProbe`). Its own job, not part of the
  monitoring tick: a hung bucket costs up to 15 s per request, and the tick
  must never wait on network I/O (B-447). `ObjectStoreDegraded` reads the rows
  this job writes.
  """

  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 55]

  alias OpsCenter.Monitoring.ObjectStoreProbe

  require Logger

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(second: 50)

  @impl Oban.Worker
  def perform(_job) do
    samples = ObjectStoreProbe.run()
    failing = Enum.count(samples, &(&1["class"] != "ok"))

    if failing > 0 do
      Logger.warning("ObjectStoreProbe: #{failing} of #{length(samples)} bucket(s) failing")
    end

    :ok
  end
end
