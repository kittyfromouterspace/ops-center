defmodule OpsCenter.BackgroundProcesses.Health do
  @moduledoc "B-46: the rows the background-process rules read (no I/O beyond the database)."

  alias OpsCenter.Domain.BackgroundProcessState
  alias OpsCenter.Domain.Project

  @spec snapshot() :: [%{state: struct(), project: String.t()}]
  def snapshot do
    case BackgroundProcessState.all_states!(authorize?: false) do
      [] ->
        []

      states ->
        slugs = Project |> Ash.read!(authorize?: false) |> Map.new(&{&1.id, &1.slug})

        for s <- states,
            slug = Map.get(slugs, s.project_id),
            slug != nil,
            do: %{state: s, project: slug}
    end
  end
end
