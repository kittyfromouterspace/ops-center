defmodule OpsCenter.Planning.Validations.RequireMission do
  @moduledoc """
  B-5431: a ticket names at least one mission.

  A ticket with no mission is readable by every signed-in user and key, so
  the mission is what keeps a ticket to its members.

    * `on: :create`: `project_slugs` must name at least one existing mission.
      A slug that names none is ignored beside one that does (B-298).
    * `on: :update`: when `project_slugs` is given, a ticket that has a
      mission keeps at least one. Leaving the argument out changes nothing,
      and a ticket from before this rule, with no mission, stays editable.

  Runs for every caller, also one that skips authorization. The one way
  past it is `Missions.filing_opts/1`, for the control plane's own filers.
  """

  use Ash.Resource.Validation

  alias OpsCenter.Planning.BacklogItemProject
  alias OpsCenter.Planning.Missions

  require Ash.Query

  @impl true
  def init(opts) do
    if opts[:on] in [:create, :update],
      do: {:ok, opts},
      else: {:error, "on: must be :create or :update"}
  end

  @impl true
  def validate(changeset, opts, _context) do
    given = Ash.Changeset.get_argument(changeset, :project_slugs)
    named = Missions.clean(given)

    cond do
      # A ticket the control plane files itself on an install with no platform
      # mission (Missions.filing_opts/1). Not reachable from a tool or a form.
      opts[:on] == :create and changeset.context[:system_filing] == true and named == [] -> :ok
      opts[:on] == :update and is_nil(given) -> :ok
      Missions.existing(named) != [] -> :ok
      opts[:on] == :update and not has_mission?(changeset.data) -> :ok
      named == [] -> refuse(opts[:on], "name at least one mission (several are allowed)")
      true -> refuse(opts[:on], "no mission has the slug #{Enum.join(named, ", ")}")
    end
  end

  defp refuse(:create, detail), do: {:error, field: :project_slugs, message: "a ticket needs a mission: #{detail}"}

  defp refuse(:update, detail),
    do: {:error, field: :project_slugs, message: "a ticket keeps at least one mission: #{detail}"}

  defp has_mission?(%{id: id}) when is_binary(id) do
    # authz: counts the links of the ticket being changed.
    BacklogItemProject
    |> Ash.Query.filter(backlog_item_id == ^id)
    |> Ash.exists?(authorize?: false)
  end

  defp has_mission?(_data), do: false
end
