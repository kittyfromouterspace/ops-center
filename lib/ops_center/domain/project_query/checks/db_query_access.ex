defmodule OpsCenter.Domain.ProjectQuery.Checks.DbQueryAccess do
  @moduledoc """
  The sole authorization gate for the read-only DB-query tool (`run_project_query`,
  B-531). Resolves the `:project` argument (a slug) → `Project` and decides access:

    * **Tagged caller** (`User.db_query_group` set) — confined to that mission group:
      authorized iff the queried project's `mission_group` equals the tag. This
      **overrides admin**, so a key keyed to the example_app group can never reach
      Local Foundation's DB and vice-versa. A tagged caller cannot reach an
      ungrouped project (its group can't match the tag).
    * **Untagged caller** (`db_query_group` nil) — the default rule: a platform
      admin may query any enabled project; anyone else may query a project only if
      they are a member of it. (So an untagged admin like the fleet owner keeps
      full access.)

  `ProjectQuery` is a data-layer-less resource whose target is an *argument*, not a
  row, so the usual `relates_to_actor_via([:project, :memberships, :user])` gate
  can't apply — this SimpleCheck carries the whole decision. The tag confines only
  the DB-query tool; it has no effect on any other access (Mission Control, project
  pages, other MCP tools).
  """
  use Ash.Policy.SimpleCheck

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectMembership

  require Ash.Query

  @impl true
  def describe(_opts), do: "actor is authorized (by db_query_group tag, else admin/membership) for the queried project"

  @impl true
  def match?(actor, %{subject: %Ash.ActionInput{arguments: args}}, _opts) do
    {:ok, allowed?(actor, args[:project])}
  end

  # Non-ActionInput context (defensive): don't hide the tool — the real gate runs
  # at call time when the project argument is present.
  def match?(_actor, _context, _opts), do: {:ok, true}

  # No project named. AshAi lists MCP tools by calling `Ash.can?` with an EMPTY
  # input (ash_ai.ex `ash_ai_pre_check?`), so returning false here would HIDE
  # run_project_query from EVERY caller. There is nothing to confine without a
  # project, and the action's required-arg validation rejects an argless real
  # call, so authorize the empty case. Confinement is enforced below once a
  # project is actually named.
  defp allowed?(_actor, slug) when not is_binary(slug) or slug == "", do: true

  defp allowed?(%{id: actor_id} = actor, slug) when is_binary(actor_id) do
    case Ash.read_one(Ash.Query.filter(Project, slug == ^slug), authorize?: false) do
      {:ok, %Project{} = project} -> authorize(actor, project)
      _ -> false
    end
  end

  # A project IS named but there is no valid actor → deny (never authorize an
  # unauthenticated real query).
  defp allowed?(_actor, _slug), do: false

  defp authorize(actor, project) do
    case Map.get(actor, :db_query_group) do
      tag when is_binary(tag) and tag != "" ->
        # Confined to the tagged group — overrides admin, denies ungrouped projects.
        project.mission_group == tag

      _ ->
        admin?(actor) or member?(actor, project.id)
    end
  end

  defp admin?(actor), do: Map.get(actor, :platform_role) == :admin

  defp member?(%{id: actor_id}, project_id) when is_binary(actor_id) do
    ProjectMembership
    |> Ash.Query.filter(user_id == ^actor_id and project_id == ^project_id)
    |> Ash.exists?(authorize?: false)
  end

  defp member?(_actor, _project_id), do: false
end
