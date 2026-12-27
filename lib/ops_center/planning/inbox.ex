defmodule OpsCenter.Planning.Inbox do
  @moduledoc """
  What is waiting for a person (B-5424, owner direction 2026-12-27).

  Two kinds of thing, kept apart in the data model and brought together only
  here:

    * **questions** asked of them on a comment (B-78,
      `BacklogActivity :waiting_for_me`). A question leaves the list when the
      person replies on the ticket page.
    * **assigned** tickets, open and not declined (B-5422,
      `BacklogItem :inbox`). An accepted ticket stays listed until it closes.

  The MCP tool `my_inbox`, the Inbox page, the "Waiting for you" section on
  the Backlog page, the sidebar badge and Mission Control all read this
  module, so their lists and counts cannot disagree.

  A question on a ticket that is also assigned to the same person is listed
  once, under assigned, with `question_waiting: true`, and counted once.

  Everything is read as the actor: the read scope of B-5423 applies.
  """

  alias OpsCenter.Access
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Planning.Assignment
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogClaim
  alias OpsCenter.Planning.BacklogItem

  require Ash.Query

  @max_rows 200
  @agent_window_days 30

  @type ticket :: %{required(:question_waiting) => boolean(), optional(atom()) => term()}
  @type waiting :: %{questions: [BacklogActivity.t()], assigned: [ticket()]}

  @doc """
  The two lists for `actor`. Options narrow the assigned list only: `:agent`
  (an agent name: that agent's tickets plus those with no agent), `:state`
  (`:pending` or `:accepted`) and `:project` (a mission slug).

  An assigned ticket is a map of the ticket's fields plus `:question_waiting`,
  with `:projects` (those the actor may see) and `:assigned_by_email` loaded.
  """
  @spec waiting(term(), keyword()) :: waiting()
  def waiting(actor, opts \\ [])

  def waiting(%{id: id} = actor, opts) when is_binary(id) do
    questions = questions(actor)
    asked = MapSet.new(questions, & &1.backlog_item_id)
    assigned = assigned(actor, opts)
    assigned_ids = MapSet.new(assigned, & &1.id)

    %{
      questions: Enum.reject(questions, &MapSet.member?(assigned_ids, &1.backlog_item_id)),
      assigned:
        Enum.map(assigned, fn item ->
          item |> Map.from_struct() |> Map.put(:question_waiting, MapSet.member?(asked, item.id))
        end)
    }
  end

  def waiting(_actor, _opts), do: %{questions: [], assigned: []}

  @doc """
  The numbers behind a badge: open questions, pending assignments (accepted
  ones are listed but no longer ask for anything), and their sum.
  """
  @spec counts(term()) :: %{
          questions: non_neg_integer(),
          pending: non_neg_integer(),
          total: non_neg_integer()
        }
  def counts(actor), do: counts_of(waiting(actor))

  @doc "The same numbers from lists already loaded."
  @spec counts_of(waiting()) :: %{
          questions: non_neg_integer(),
          pending: non_neg_integer(),
          total: non_neg_integer()
        }
  def counts_of(%{questions: questions, assigned: assigned}) do
    pending = Enum.count(assigned, &(&1.assignment_state == :pending))
    %{questions: length(questions), pending: pending, total: length(questions) + pending}
  end

  @doc "Open tickets `actor` asked for, newest first, with assignee and state."
  @spec sent(term()) :: [BacklogItem.t()]
  def sent(%{id: id} = actor) when is_binary(id) do
    BacklogItem
    |> Ash.Query.for_read(:sent, %{}, actor: actor)
    |> Ash.Query.limit(@max_rows)
    |> read(actor)
  end

  def sent(_actor), do: []

  @doc """
  The missions `actor` may send a ticket to, by name: every mission for a
  fleet operator, otherwise those where they are owner, admin or member (a
  viewer cannot send).
  """
  @spec missions(term()) :: [Project.t()]
  def missions(%{id: id} = actor) when is_binary(id) do
    projects = Project |> Ash.Query.for_read(:read, %{}, actor: actor) |> read(actor)

    projects =
      if Access.fleet_operator?(actor) do
        projects
      else
        # authz: the actor's own memberships.
        ids =
          ProjectMembership
          |> Ash.Query.filter(user_id == ^id and role in [:owner, :admin, :member])
          |> Ash.read!(authorize?: false)
          |> MapSet.new(& &1.project_id)

        Enum.filter(projects, &MapSet.member?(ids, &1.id))
      end

    Enum.sort_by(projects, &String.downcase(&1.name || &1.slug))
  end

  def missions(_actor), do: []

  @doc """
  The e-mail labels `actor` may pick as assignee of `ticket` (a ticket with
  `:projects` loaded as the actor, or a mission): the active members of its
  missions and the platform admins, the list `list_assignees` gives. For a
  ticket with no mission the actor can see: every active user for backlog
  staff, the platform admins for anyone else. The server still checks the
  person chosen (`AssignmentStep`).
  """
  @spec candidates(Project.t() | map(), term()) :: [String.t()]
  def candidates(%Project{} = project, _actor), do: labels([project])

  def candidates(%{projects: [_ | _] = projects}, _actor), do: labels(projects)

  def candidates(_ticket, actor) do
    query =
      if Access.backlog_staff?(actor),
        do: Assignment.query(),
        else: Ash.Query.filter(Assignment.query(), platform_role == :admin)

    # authz: labels only; an admin's address is what list_assignees shows to
    # every member, and backlog staff read every ticket and its people.
    query
    |> Ash.read!(authorize?: false)
    |> Enum.map(&to_string(&1.email))
    |> Enum.sort()
  end

  @doc "The people of `list_assignees` for one mission: label, role, agents, ticket_owner."
  def people(project) do
    # authz: the caller may see this mission; its members are what they asked for.
    members =
      ProjectMembership
      |> Ash.Query.filter(project_id == ^project.id and user.status == :active)
      |> Ash.Query.load(:user)
      |> Ash.read!(authorize?: false)
      |> Map.new(&{&1.user_id, {&1.user, to_string(&1.role)}})

    admins =
      Assignment.query()
      |> Ash.Query.filter(platform_role == :admin)
      |> Ash.read!(authorize?: false)
      |> Map.new(&{&1.id, {&1, "platform admin"}})

    everyone = Map.merge(admins, members)
    agents = recent_agents(Map.keys(everyone))

    everyone
    |> Enum.map(fn {id, {user, role}} ->
      %{
        "label" => to_string(user.email),
        "role" => role,
        "agents" => Map.get(agents, id, []),
        "ticket_owner" => project.ticket_owner_id == id
      }
    end)
    |> Enum.sort_by(& &1["label"])
  end

  # Agent names these people claimed with lately: the only place a name exists.
  defp recent_agents(user_ids) do
    since = DateTime.shift(DateTime.utc_now(), day: -@agent_window_days)

    BacklogClaim
    |> Ash.Query.filter(actor_id in ^user_ids and renewed_at > ^since)
    |> Ash.Query.select([:actor_id, :agent])
    |> Ash.read!(authorize?: false)
    |> Enum.group_by(& &1.actor_id, & &1.agent)
    |> Map.new(fn {id, names} -> {id, names |> Enum.uniq() |> Enum.sort()} end)
  end

  defp labels(projects) do
    projects
    |> Enum.flat_map(&people/1)
    |> Enum.map(& &1["label"])
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp questions(actor) do
    BacklogActivity
    |> Ash.Query.for_read(:waiting_for_me, %{}, actor: actor)
    |> Ash.Query.limit(@max_rows)
    |> read(actor)
  end

  defp assigned(actor, opts) do
    args =
      opts
      |> Keyword.take([:agent, :state, :project])
      |> Map.new()
      |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

    BacklogItem
    |> Ash.Query.for_read(:inbox, args, actor: actor)
    |> Ash.Query.load([:projects, :assigned_by_email])
    |> Ash.Query.limit(@max_rows)
    |> read(actor)
  end

  # A read that fails (a bad option, the database away) is an empty list here:
  # the inbox sits on every page and must not take the page down.
  defp read(query, actor) do
    case Ash.read(query, actor: actor) do
      {:ok, rows} -> rows
      {:error, _} -> []
    end
  end
end
