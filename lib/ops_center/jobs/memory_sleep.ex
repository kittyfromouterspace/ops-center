defmodule OpsCenter.Jobs.MemorySleep do
  @moduledoc """
  Scheduled "sleep" for fleet-wide project memory (B-244/B-245 Phase 2).

  Coding agents and the bulk harvester stage raw, possibly noisy notes into the
  durable `OpsCenter.Agent.MemoryStaging` buffer. This worker runs the sleep
  phase on a schedule: for every project with staged notes it calls
  `OpsCenter.Agent.Memory.sleep_project/2`, which distills the batch (LLM when
  configured, else heuristic) into permanent, project-scoped memory and clears
  the staged rows.

  Idempotent: with no staged notes it is a no-op; a missed tick just means the
  next run distills a slightly larger batch.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Agent.Memory

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    case Memory.pending_staging_projects() do
      [] ->
        :ok

      slugs ->
        Enum.each(slugs, &sleep/1)
        :ok
    end
  end

  defp sleep(slug) do
    case Memory.sleep_project(slug) do
      {:ok, result} ->
        if result.promoted > 0 or result.candidates > 0 do
          Logger.info(
            "MemorySleep: #{slug} candidates=#{result.candidates} distilled=#{result.distilled} promoted=#{result.promoted}"
          )
        end

      {:error, reason} ->
        Logger.warning("MemorySleep: sleep_project(#{slug}) failed: #{inspect(reason)}")
    end
  end
end
