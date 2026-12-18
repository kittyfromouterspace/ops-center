defmodule Mix.Tasks.OpsCenter.Memory.Harvest do
  @shortdoc "Harvest local coding-agent sessions into project memory (B-244/B-245)"

  @moduledoc """
  Background auto-learn: read this machine's coding-agent transcripts (Claude
  Code, Codex, OpenCode, Gemini) and distill the ones relevant to a project
  into that project's permanent memory.

  Since B-2164 this task is a thin CLI over the shared pipeline in
  `Recollect.Learner.Harvest` (slug mapping, consent gate, incremental
  cursors, extraction live there); what stays here is the fleet store sink
  (`OpsCenter.Agent.Memory.HarvestSink`: stage → sleep-distill per batch) and
  the DB-backed cursors (`OpsCenter.Agent.Memory.Checkpoint`).

  By default only sessions relevant to the project are imported: the slug
  mapping (`Recollect.Learner.ProjectMapping`) matches each coding agent's
  project keys (e.g. `-home-dev-code-example_app`) to the OpsCenter slug by
  name. Use `--all-sessions` or `--match STR` to override.

  Reading local agent transcripts is **consent-gated per machine** via
  `Recollect.Learner.Consent` (default `~/.config/recollect/consent.json`;
  manage with `mix recollect.harvest --grant claude_code`). `--no-consent`
  bypasses the gate (not recommended).

      mix ops_center.memory.harvest --project ops_center --dry-run
      mix ops_center.memory.harvest --project ops_center
      mix ops_center.memory.harvest --project ops_center --no-llm
      mix ops_center.memory.harvest --project ops_center --out memories.jsonl

  ## Options

    * `--project SLUG`  (required) project slug to scope memories under,
                        or `"shared"` for the cross-team pool.
    * `--agent NAME`    only this agent (claude_code | codex | opencode | gemini).
    * `--match STR`     only sessions whose derived project path contains STR
                        (bypasses the automatic slug mapping).
    * `--all-sessions`  import every agent session (bypass the slug mapping).
    * `--dry-run`       print what would be staged, write nothing.
    * `--out FILE`      append raw extracted notes as JSONL (for transport/import)
                        instead of distilling into the store.
    * `--limit N`       cap the number of notes processed.
    * `--batch N`       staging batch size before each sleep (default 15).
    * `--no-llm`        force the heuristic distiller (skip the LLM).
    * `--full`          ignore the incremental checkpoint; re-import everything.
    * `--no-consent`    skip the per-agent consent gate.

  Incremental: the store path skips sessions older than this machine+user's last
  successful harvest (checkpoints are per `user@hostname`, so each laptop tracks
  its own `~/.claude`/`~/.codex`). `--full` re-imports everything. `--dry-run`
  and `--out` always preview the full relevant set and never touch the cursors.

  Sinks: by default notes are distilled + written through `OpsCenter.Agent.Memory`
  (requires DB access — run in-cluster or against a reachable DB). `--out` and
  `--dry-run` need no DB. Remote laptops without DB access can also push
  directly over MCP with `mix recollect.harvest --project SLUG --sink mcp`
  (B-2163; works from any checkout with the recollect dep).
  """

  use Mix.Task

  alias OpsCenter.Agent.Memory
  alias OpsCenter.Agent.Memory.Checkpoint
  alias OpsCenter.Agent.Memory.HarvestSink
  alias Recollect.Learner.Harvest

  @switches [
    project: :string,
    agent: :string,
    match: :string,
    dry_run: :boolean,
    out: :string,
    limit: :integer,
    llm: :boolean,
    batch: :integer,
    all_sessions: :boolean,
    full: :boolean,
    consent: :boolean
  ]

  @impl Mix.Task
  def run(argv) do
    {opts, _argv} = OptionParser.parse!(argv, strict: @switches)
    project = opts[:project] || Mix.raise("--project SLUG is required")
    sink = sink_for(opts, project)

    if store_sink?(sink) do
      Mix.Task.run("app.start")
      preflight_scope!(project)
    end

    # Store path: DB-backed cursors, read unless --full, advanced after a
    # clean slug-mapped run (by Recollect.Learner.Harvest).
    # Passthrough sinks keep the historical full-preview semantics: no
    # cursor read, no cursor write.
    harvest_opts =
      Keyword.merge(
        [
          project: project,
          agents: agent_opt(opts[:agent]),
          match: opts[:match],
          all_sessions: opts[:all_sessions] || false,
          limit: opts[:limit],
          sink: sink,
          consent: if(Keyword.get(opts, :consent, true), do: :enforce, else: :off),
          log: fn msg -> Mix.shell().info(msg) end
        ],
        if store_sink?(sink) do
          [checkpoint: Checkpoint, full: opts[:full] || false]
        else
          [full: true, record: false]
        end
      )

    result = Harvest.run(harvest_opts)

    Mix.shell().info(
      "\nproject=#{project} sink=#{describe_sink(sink)} records=#{result.count} " <>
        "sink_result=#{inspect(result.sink_result)}"
    )
  end

  defp sink_for(opts, project) do
    cond do
      opts[:dry_run] ->
        :dry_run

      opts[:out] ->
        {Recollect.Learner.Harvest.Sink.Jsonl, [path: opts[:out]]}

      true ->
        {HarvestSink,
         [
           project: project,
           batch: opts[:batch] || 15,
           llm: Keyword.get(opts, :llm, true),
           log: fn msg -> Mix.shell().info(msg) end
         ]}
    end
  end

  defp store_sink?({HarvestSink, _}), do: true
  defp store_sink?(_), do: false

  defp describe_sink(:dry_run), do: "dry_run"
  defp describe_sink({HarvestSink, _}), do: "store"
  defp describe_sink({mod, opts}), do: "#{inspect(mod)}(#{inspect(opts)})"

  # Fail fast (and clearly) if the project's scope can't be resolved — the
  # store sink writes to the connected DB, which must have this Project row
  # (or "ops"/"shared"/"group:<slug>"). Avoids a mid-batch crash.
  defp preflight_scope!(project) do
    case Memory.resolve_scope(project) do
      {:ok, _} ->
        :ok

      {:error, _} ->
        Mix.raise(
          "project \"#{project}\" not found in the connected database — the store sink needs the Project row " <>
            "(use --out/--dry-run for a DB-free run, or point at a DB that has it)"
        )
    end
  end

  defp agent_opt(nil), do: :all
  defp agent_opt(name), do: String.to_atom(name)
end
