defmodule OpsCenter.Agent.Memory.LearningLoopWorker do
  @moduledoc """
  Oban worker for scheduled operational learning imports.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Agent.Memory.LearningLoop

  @impl Oban.Worker
  def perform(_job) do
    summary = LearningLoop.sync_all()

    if summary.failed == 0 do
      :ok
    else
      {:error, {:learning_loop_failed, summary.failed, summary.failures}}
    end
  end
end
