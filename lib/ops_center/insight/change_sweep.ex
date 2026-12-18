defmodule OpsCenter.Insight.ChangeSweep do
  @moduledoc """
  B-2479 follow-up: deploys and builds as `:change` signals.

  A sweep, not a hook, on purpose: `build_artifacts` rows are written by
  build_agent straight to the database (its scoped writer role, B-022), so an
  Ash `after_action` would never see them. Run from the correlation job each
  minute, it reads the last `@window_s` of

    * `swap_attempts` — one signal when an attempt starts (a deploy began on a
      server: `"swap_attempts:<id>:start"`) and one when it ends, with its
      outcome (`":end"`);
    * `build_artifacts` that are `:ready` — a new image exists
      (`"build_artifacts:<id>:ready"`);

  and emits each one exactly once: a `source_ref` that already has a signal is
  skipped, so the sweep is idempotent and a missed minute is caught up by the
  next. Observed at the row's own timestamp, not the sweep's.
  """

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Signals

  require Ash.Query
  require Logger

  @window_s 2 * 3600

  @doc "Emit the change signals not yet recorded. Returns how many were emitted."
  @spec run(DateTime.t()) :: non_neg_integer()
  def run(now \\ DateTime.utc_now()) do
    since = DateTime.shift(now, second: -@window_s)
    slug = Map.new(Ash.read!(Project, authorize?: false), &{&1.id, &1.slug})
    server = Map.new(Ash.read!(Server, authorize?: false), &{&1.id, &1.name})

    candidates = swap_signals(since, slug, server) ++ build_signals(since, slug)
    seen = existing(Enum.map(candidates, & &1.source_ref))

    fresh = Enum.reject(candidates, &MapSet.member?(seen, &1.source_ref))
    Enum.each(fresh, &Signals.emit/1)
    length(fresh)
  rescue
    e ->
      Logger.warning("Insight.ChangeSweep failed: #{Exception.message(e)}")
      0
  end

  defp swap_signals(since, slug, server) do
    SwapAttempt
    |> Ash.Query.filter(started_at >= ^since or ended_at >= ^since)
    |> Ash.read!(authorize?: false)
    |> Enum.flat_map(fn a ->
      entities = refs(slug[a.project_id], server[a.server_id])

      facts = %{
        "change" => "deploy",
        "placement" => a.placement_name || "default",
        "target_version" => short(a.target_version),
        "previous_version" => short(a.previous_version)
      }

      start = %{
        kind: :change,
        source_ref: "swap_attempts:#{a.id}:start",
        entities: entities,
        facts: Map.put(facts, "phase", "started"),
        observed_at: a.started_at
      }

      ended =
        if a.ended_at,
          do: [
            %{
              kind: :change,
              source_ref: "swap_attempts:#{a.id}:end",
              entities: entities,
              facts: Map.merge(facts, %{"phase" => "ended", "outcome" => to_string(a.outcome)}),
              observed_at: a.ended_at
            }
          ],
          else: []

      if DateTime.before?(a.started_at, since), do: ended, else: [start | ended]
    end)
  end

  defp build_signals(since, slug) do
    BuildArtifact
    |> Ash.Query.filter(status == :ready and build_finished_at >= ^since)
    |> Ash.read!(authorize?: false)
    |> Enum.map(fn b ->
      %{
        kind: :change,
        source_ref: "build_artifacts:#{b.id}:ready",
        entities: refs(slug[b.project_id], nil),
        facts: %{
          "change" => "build",
          "artifact" => short(b.artifact_hash),
          "source_ref" => short(b.source_ref)
        },
        observed_at: b.build_finished_at
      }
    end)
  end

  defp existing([]), do: MapSet.new()

  defp existing(refs) do
    Signal
    |> Ash.Query.filter(kind == :change and source_ref in ^refs)
    |> Ash.Query.select([:source_ref])
    |> Ash.read!(authorize?: false)
    |> MapSet.new(& &1.source_ref)
  end

  defp refs(project, server) do
    Enum.reject(
      ["project:#{project}", server && "server:#{server}"],
      &(is_nil(&1) or &1 == "project:")
    )
  end

  defp short(nil), do: nil
  defp short(s), do: String.slice(to_string(s), 0, 12)
end
