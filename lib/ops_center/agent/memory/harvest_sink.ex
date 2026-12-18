defmodule OpsCenter.Agent.Memory.HarvestSink do
  @moduledoc """
  Fleet store sink for `Recollect.Learner.Harvest` (B-2164): stage the raw
  extracted notes into the fleet-wide staging buffer in batches, then run the
  "sleep" phase (`Memory.sleep_project/2` → `Recollect.Sleep`) per batch,
  which distills each batch — via the configured LLM when credentials are
  present, else an importance + overlap heuristic — and promotes only the
  high-signal survivors into permanent, project-scoped memory.

  A failed sleep does not fail the run: the staged notes stay in the buffer
  and the hourly `OpsCenter.Jobs.MemorySleep` drains them later, so the
  harvest cursor may still advance.

  ## Options

    * `:project` (required) — target scope (slug, `"shared"`, `"ops"`,
      `"group:<slug>"`)
    * `:batch` — staging batch size before each sleep (default 15)
    * `:llm` — use the LLM distiller (default true; false forces heuristic)
    * `:log` — `fn binary -> any` (default silent)
  """

  @behaviour Recollect.Learner.Harvest.Sink

  alias OpsCenter.Agent.Memory
  alias Recollect.Learner.Harvest

  @default_batch 15

  @impl true
  def push(records, opts) do
    project =
      opts[:project] || raise ArgumentError, "HarvestSink requires :project (target scope)"

    batch = opts[:batch] || @default_batch
    use_llm = Keyword.get(opts, :llm, true)
    log = Keyword.get(opts, :log, fn _ -> :ok end)

    {candidates, distilled, promoted} =
      records
      |> Enum.chunk_every(batch)
      |> Enum.reduce({0, 0, 0}, fn chunk, {c, d, p} ->
        staged =
          Enum.count(chunk, fn record ->
            match?(
              {:ok, _},
              Memory.stage_for_project(record.content, project,
                importance: Harvest.importance(record.content),
                tags: record.tags,
                metadata: record.metadata
              )
            )
          end)

        case Memory.sleep_project(project, use_llm: use_llm, agent: "harvest") do
          {:ok, result} ->
            log.("• batch: staged #{staged} → distilled #{result.distilled} → promoted #{result.promoted}")

            {c + result.candidates, d + result.distilled, p + result.promoted}

          {:error, reason} ->
            log.("• batch: staged #{staged} → sleep failed: #{inspect(reason)} (buffer kept for the hourly drain)")

            {c, d, p}
        end
      end)

    {:ok, %{candidates: candidates, distilled: distilled, promoted: promoted}}
  end
end
