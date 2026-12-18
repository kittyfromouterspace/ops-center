defmodule OpsCenter.Domain.Alert.Preparations.ScopeFilter do
  @moduledoc """
  The `project` / `category` / `owned_only` arguments shared by the alert
  board reads (`:active`, `:open`, `:acknowledged`, `:recent`).

    * `project` (slug) — alerts that project should SEE: the ones it owns plus
      the ones it is affected by (a shared database, a host it runs on).
    * `owned_only` — narrow `project` to the alerts it owns. This is the agent's
      batch: "the dependency alerts *in* other_app", not "everything on a
      host other_app happens to share".
    * `category` — `OpsCenter.Monitoring.Category` value.

  All optional; with none set the read is unchanged. They compose with the read
  policy, never widen it: a `project` filter on a project you cannot see
  returns nothing.
  """
  use Ash.Resource.Preparation

  require Ash.Query

  @impl true
  def prepare(query, _opts, _context) do
    query
    |> filter_project(
      Ash.Query.get_argument(query, :project),
      Ash.Query.get_argument(query, :owned_only)
    )
    |> filter_category(Ash.Query.get_argument(query, :category))
  end

  defp filter_project(query, slug, _owned_only) when slug in [nil, ""], do: query

  defp filter_project(query, slug, true), do: Ash.Query.filter(query, project.slug == ^slug)

  defp filter_project(query, slug, _), do: Ash.Query.filter(query, exists(affected_projects, slug == ^slug))

  defp filter_category(query, nil), do: query
  defp filter_category(query, category), do: Ash.Query.filter(query, category == ^category)
end
